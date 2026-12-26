import Foundation
import SwiftAIProvider
import SwiftAITransport
import Testing
@testable import SwiftAI

// ai 7.1.5, realtime-event-channel.test.ts. Native commands await the
// serial codec and socket write. The provider owns acknowledgment semantics.
private enum RealtimeQueueFixtureError: Error, Equatable {
    case codec
}

private struct RealtimeQueueCodec: AIRealtimeModelV4 {
    let providerID = "test"
    let modelID = "fake"
    let encode: @Sendable (AIRealtimeClientEvent) async throws -> AIRealtimeWireMessage?

    func getWebSocketConfig(token: String, url: String) -> AIRealtimeWebSocketConfiguration {
        AIRealtimeWebSocketConfiguration(url: url)
    }
    func buildSessionConfig(_ config: AIRealtimeSessionConfiguration) -> JSONValue { [:] }
    func serializeClientEvent(_ event: AIRealtimeClientEvent) async throws -> AIRealtimeWireMessage? {
        try await encode(event)
    }
}

private actor RealtimeQueueSocket: AIDuplexWebSocketConnection {
    nonisolated var events: AsyncThrowingStream<AIDuplexWebSocketEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    private(set) var writes: [AIDuplexWebSocketMessage] = []

    func send(_ message: AIDuplexWebSocketMessage) async throws { writes.append(message) }
    func close(code: Int, reason: Data?) async {}
}

@Test func realtimeSendQueueAllowsLaterCommandsAfterCodecFailure() async throws {
    let model = RealtimeQueueCodec { command in
        if command == .responseCancel { throw RealtimeQueueFixtureError.codec }
        return .text("next")
    }
    let ready = AIRealtimeReadyGate()
    await ready.succeed()
    let socket = RealtimeQueueSocket()
    let queue = AIRealtimeSendQueue(model: model, connection: socket, readyGate: ready, intent: .conversation)
    await #expect(throws: RealtimeQueueFixtureError.codec) { try await queue.send(.responseCancel) }
    try await queue.send(.inputAudioCommit)
    #expect(await socket.writes == [.text("next")])
}

@Test(arguments: [false, true])
func realtimeSendQueueBoundsPendingWorkAndIgnoresDisposedCodec(_ close: Bool) async throws {
    let started = AIAbortController()
    let gate = AIAbortController()
    let codec = RealtimeQueueCodec { event in
        started.abort()
        _ = await gate.signal.waitUntilAborted()
        return .text(event == .inputAudioCommit ? "first" : "second")
    }
    let ready = AIRealtimeReadyGate()
    await ready.succeed()
    let socket = RealtimeQueueSocket()
    let queue = AIRealtimeSendQueue(model: codec, connection: socket, readyGate: ready, intent: .conversation, maximumPending: 1)
    let first = Task { try await queue.send(.inputAudioCommit) }
    _ = await started.signal.waitUntilAborted()
    await #expect(throws: AIError.invalidArgument(argument: "event", message: "Realtime outgoing queue is full.")) {
        try await queue.send(.responseCancel)
    }
    if close { await queue.close() }
    gate.abort()
    if close {
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await socket.writes.isEmpty)
        await #expect(throws: AIRealtimeSessionError.closed) { try await queue.send(.responseCancel) }
    } else {
        try await first.value
        try await queue.send(.responseCancel)
        #expect(await socket.writes == [.text("first"), .text("second")])
    }
}

// ai/realtime/realtime-command-tracker.test.ts
@Suite struct RealtimeCommandTrackerTests {
    private func command(_ kind: Int, _ id: String) -> AIRealtimeClientEvent {
        switch kind {
        case 0: return .inputAudioAppendWithEventID(audio: "AAAA", eventID: id)
        case 1: return .sessionStart(.init(), eventID: id)
        case 2: return .sessionClose(eventID: id)
        case 3: return .sessionUpdateWithEventID(.init(), eventID: id)
        case 4: return .contextAppend(content: "context", delegationID: nil, eventID: id)
        case 5: return .inputAudioMute(eventID: id)
        default: return .inputAudioUnmute(eventID: id)
        }
    }

    private let duplicate = AIError.invalidArgument(argument: "eventID", message: "Realtime command ID was already used. Retry with a fresh eventId.")
    private let full = AIError.invalidArgument(argument: "eventID", message: "Too many pending realtime commands.")

    @Test(arguments: 0...2) func turnover(_ kind: Int) async throws {
        let ready = AIRealtimeReadyGate()
        await ready.succeed()
        let socket = RealtimeQueueSocket()
        let codec = RealtimeQueueCodec { _ in .text("command") }
        let queue = AIRealtimeSendQueue(model: codec, connection: socket, readyGate: ready, intent: .conversation)
        for i in 0..<4100 { try await queue.send(command(kind, "id-\(i)")) }
        #expect(await socket.writes.count == 4100)
        await #expect(throws: duplicate) { try await queue.send(command(kind, "id-4099")) }
        await queue.receive(.correlatedError(message: "late", code: nil, clientEventID: "id-4099", raw: [:]))
        await #expect(throws: duplicate) { try await queue.send(command(kind, "id-4099")) }
        try await queue.send(command(kind, "corrected"))
        try await queue.send(command(kind, "id-0"))
        try await queue.send(command(5, "mute"))
        try await queue.send(command(3, "update"))
    }

    @Test(arguments: 3...6) func successfulSendWaitsForAckOrRejection(_ kind: Int) throws {
        var tracker = AIRealtimeCommandTracker()
        for i in 0..<512 { #expect(try tracker.begin(command(kind, "id-\(i)"))?.waits == true) }
        #expect(throws: full) { _ = try tracker.begin(command(kind, "overflow")) }
        tracker.receive(.commandAcknowledged(command: "ok", clientEventID: "id-0", raw: [:]))
        _ = try tracker.begin(command(kind, "after-ack"))
        #expect(throws: full) { _ = try tracker.begin(command(kind, "overflow")) }
        tracker.receive(.correlatedError(message: "rejected", code: nil, clientEventID: "id-1", raw: [:]))
        _ = try tracker.begin(command(kind, "after-error"))
        #expect(throws: duplicate) { _ = try tracker.begin(command(kind, "id-1")) }
    }

    @Test(arguments: 0...2) func failedCommandsKeepIDs(_ kind: Int) async throws {
        let ready = AIRealtimeReadyGate()
        await ready.succeed()
        let codec = RealtimeQueueCodec { event in
            if String(describing: event).contains("failed-") { throw RealtimeQueueFixtureError.codec }
            return .text("sent")
        }
        let queue = AIRealtimeSendQueue(model: codec, connection: RealtimeQueueSocket(), readyGate: ready, intent: .conversation)
        for i in 0..<600 {
            await #expect(throws: RealtimeQueueFixtureError.codec) { try await queue.send(command(kind, "failed-\(i)")) }
            try await queue.send(command(kind, "retry-\(i)"))
        }
        await queue.receive(.correlatedError(message: "late", code: nil, clientEventID: "failed-599", raw: [:]))
        for id in ["failed-599", "retry-599"] {
            await #expect(throws: duplicate) { try await queue.send(command(kind, id)) }
        }
        try await queue.send(command(kind, "fresh"))
    }

    @Test func unresolvedNoAck() throws {
        var tracker = AIRealtimeCommandTracker()
        for i in 0..<512 { #expect(try tracker.begin(command(0, "id-\(i)"))?.waits == false) }
        #expect(throws: full) { _ = try tracker.begin(command(0, "overflow")) }
        for i in 0..<512 { tracker.complete("id-\(i)") }
        _ = try tracker.begin(command(0, "admitted"))
    }
}
