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
