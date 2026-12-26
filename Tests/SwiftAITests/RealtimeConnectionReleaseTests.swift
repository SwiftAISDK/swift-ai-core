import Foundation
import SwiftAIProvider
import SwiftAITransport
import Testing
@testable import SwiftAI

private actor DirectSocket: AIDuplexWebSocketTransport, AIDuplexWebSocketConnection {
    private nonisolated let pipe = AsyncThrowingStream<AIDuplexWebSocketEvent, Error>.makeStream()
    nonisolated var events: AsyncThrowingStream<AIDuplexWebSocketEvent, Error> { pipe.stream }
    nonisolated func receive(_ event: AIDuplexWebSocketEvent) { pipe.continuation.yield(event) }
    private(set) var writes: [AIDuplexWebSocketMessage] = []
    private(set) var closes: [Int] = []
    private(set) var request: AIDuplexWebSocketRequest?
    func connect(_ request: AIDuplexWebSocketRequest) async throws -> any AIDuplexWebSocketConnection {
        self.request = request
        return self
    }
    func send(_ message: AIDuplexWebSocketMessage) async throws { writes.append(message) }
    func close(code: Int, reason: Data?) async {
        closes.append(code)
        pipe.continuation.finish()
    }
    func waitForWriteCount(_ count: Int) async throws {
        for _ in 0..<500 {
            if writes.count >= count { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw AIRealtimeConnection.Failure.closeTimedOut
    }
}

private struct DirectModel: AIRealtimeModelV4 {
    let providerID = "fixture"
    let modelID = "realtime"
    var startup: AIRealtimeStartupMode = .sessionUpdate
    var final: AIRealtimeFinalizationMode = .transportClose
    var supported = true
    var failure: AIRealtimeClientEvent?
    var block: AIAbortController?
    var capabilities: AIRealtimeModelCapabilities? {
        .init(conversation: .turnBased, transports: [.webSocket], connections: supported ? [.serverWebSocket] : [.clientSecretWebSocket],
              startup: startup, finalization: final)
    }
    func getWebSocketConfig(token: String, url: String) -> AIRealtimeWebSocketConfiguration { .init(url: url) }
    func getResolvedServerWebSocketConfig(intent: AIRealtimeSessionIntent) async throws -> AIRealtimeWebSocketConfiguration {
        .init(url: "wss://example.com/" + intent.rawValue, protocols: ["protocol"], headers: ["x-api-key": "test"])
    }
    func buildSessionConfig(_ config: AIRealtimeSessionConfiguration) -> JSONValue { [:] }
    func serializeClientEvent(_ event: AIRealtimeClientEvent, intent: AIRealtimeSessionIntent) async throws -> AIRealtimeWireMessage? {
        try await serializeClientEvent(event)
    }
    func serializeClientEvent(_ event: AIRealtimeClientEvent) async throws -> AIRealtimeWireMessage? {
        if event == failure { throw AIError.invalidArgument(argument: "event", message: "unsupported") }
        switch event {
        case .sessionUpdate: return .text("session-update")
        case .sessionStart: return .text("session-start")
        case .sessionClose: return .text("session-close")
        case .inputAudioAppend(let data):
            if let block { _ = await block.signal.waitUntilAborted() }
            return .json(["audio": .string(data)])
        case .inputVideoAppend(let frame, let mime, let id):
            return .json(["frame": .string(frame), "mime": .string(mime), "id": .string(id ?? "")])
        case .inputAudioCommit: return .text("finalize")
        case .inputAudioClear: return .binary(Data([1, 2]))
        default: return nil
        }
    }
    func getHealthCheckResponse(_ raw: JSONValue) async throws -> AIRealtimeWireMessage? {
        raw["type"] == "ping" ? .text("pong") : nil
    }
}

private func direct(_ socket: DirectSocket, _ model: DirectModel = .init(), signal: AIAbortSignal? = nil) async throws -> AIRealtimeConnection {
    socket.receive(.opened(protocol: nil))
    return try await AI.connectRealtime(model: model, sessionConfiguration: nil, webSocketTransport: socket, abortSignal: signal)
}

@Suite(.timeLimit(.minutes(1))) struct RealtimeConnectionReleaseTests {
    @Test(arguments: [AIRealtimeStartupMode.sessionStart, .sessionUpdate])
    func startupAndServerIntent(_ startup: AIRealtimeStartupMode) async throws {
        let socket = DirectSocket()
        socket.receive(.opened(protocol: nil))
        let connection = try await AI.connectRealtime(model: DirectModel(startup: startup), intent: .transcription, webSocketTransport: socket)
        let request = try #require(await socket.request)
        #expect(request.url.absoluteString == "wss://example.com/transcription")
        #expect(request.headers == ["x-api-key": "test"])
        #expect(request.protocols == ["protocol"])
        #expect(await socket.writes == [.text(startup.rawValue)])
        await connection.close()
        await connection.close()
        #expect(await socket.closes == [1000])
    }

    @Test func manualSendsAndHealthCheck() async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket, .init(failure: .responseCancel))
        #expect(await socket.writes.isEmpty)
        await #expect(throws: AIError.invalidArgument(argument: "event", message: "unsupported")) { try await connection.send(.responseCancel) }
        try await connection.send(.inputAudioAppend(audio: "AA=="))
        try await connection.send(.responseCreate())
        try await connection.send(.inputAudioCommit)
        try await connection.send(.inputAudioClear)
        let iterator = connection.events.makeAsyncIterator()
        let next = Task { try await iterator.next() }
        socket.receive(.message(.text(#"{"type":"ping"}"#)))
        #expect(try await next.value == .custom(rawType: "ping", raw: ["type": "ping"]))
        #expect(await socket.writes == [.text(#"{"audio":"AA=="}"#), .text("finalize"), .binary(Data([1,2])), .text("pong")])
        socket.receive(.closed(.normalClosure))
        #expect(try await iterator.next() == nil)
        await #expect(throws: AIRealtimeConnection.Failure.alreadyIterated) { try await connection.events.makeAsyncIterator().next() }
        await connection.close()
        #expect(await socket.closes.isEmpty)
    }

    @Test func protocolErrorAfterBufferedMessage() async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket)
        socket.receive(.message(.binary(Data(#"{"type":"first"}"#.utf8))))
        socket.receive(.message(.text("invalid")))
        let events = connection.events.makeAsyncIterator()
        #expect(try await events.next() == .custom(rawType: "first", raw: ["type": "first"]))
        await #expect(throws: AIRealtimeConnection.Failure.invalidJSON) { try await events.next() }
        await connection.close()
        #expect(await socket.closes == [1000])
    }

    @Test(arguments: [1000, 1011]) func finalizationDrainsOrFails(_ code: Int) async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket, .init(final: .sessionClose))
        let closing = Task { await connection.close() }
        try await socket.waitForWriteCount(1)
        let concurrent = Task { await connection.close(timeoutMilliseconds: 0) }
        await #expect(throws: AIRealtimeSessionError.closed) { try await connection.send(.inputAudioClear) }
        socket.receive(.message(.text(#"{"type":"final"}"#)))
        let metadata = AIDuplexWebSocketCloseMetadata(code: code, reason: "finalization")
        socket.receive(.closed(metadata))
        await closing.value
        await concurrent.value
        #expect(await socket.writes == [.text("session-close")])
        #expect(await socket.closes.isEmpty)
        let events = connection.events.makeAsyncIterator()
        #expect(try await events.next() == .custom(rawType: "final", raw: ["type": "final"]))
        if code == 1000 { #expect(try await events.next() == nil) }
        else { await #expect(throws: AIRealtimeSessionError.unexpectedClosure(metadata)) { try await events.next() } }
    }

    @Test(arguments: [true, false]) func firstDeadlineIncludesQueuedWork(_ stall: Bool) async throws {
        let socket = DirectSocket()
        let block = AIAbortController()
        let connection = try await direct(socket, .init(final: .sessionClose, block: stall ? block : nil))
        let send = Task { try await connection.send(.inputAudioAppend(audio: "AA==")) }
        if !stall { try await send.value }
        else { try await Task.sleep(nanoseconds: 10_000_000) }
        await connection.close(timeoutMilliseconds: 5)
        block.abort()
        _ = await send.result
        let events = connection.events.makeAsyncIterator()
        await #expect(throws: AIRealtimeConnection.Failure.closeTimedOut) { try await events.next() }
        #expect(await socket.closes == [1000])
        if stall { #expect(await socket.writes.isEmpty) }
    }

    @Test func closeAndStartupCodecFailure() async throws {
        let expected = AIError.invalidArgument(argument: "event", message: "unsupported")
        let socket = DirectSocket()
        let connection = try await direct(socket, .init(final: .sessionClose, failure: .sessionClose()))
        await connection.close()
        let events = connection.events.makeAsyncIterator()
        await #expect(throws: expected) { try await events.next() }
        #expect(await socket.closes == [1000])
        let bad = DirectSocket()
        bad.receive(.opened(protocol: nil))
        await #expect(throws: expected) {
            try await AI.connectRealtime(model: DirectModel(failure: .sessionUpdate(.init())), webSocketTransport: bad)
        }
        #expect(await bad.closes == [1000])
    }

    @Test func abortAndEarlyClose() async throws {
        let socket = DirectSocket()
        let controller = AIAbortController()
        controller.abort(reason: "stop")
        await #expect(throws: AIAbortError.self) { try await direct(socket, signal: controller.signal) }
        await #expect(throws: AIError.self) { try await direct(socket, .init(supported: false)) }
        #expect(await socket.request == nil)
        let early = DirectSocket()
        early.receive(.closed(.normalClosure))
        await #expect(throws: AIRealtimeSessionError.connectionEndedBeforeOpening) {
            try await AI.connectRealtime(model: DirectModel(), webSocketTransport: early)
        }
        let live = AIAbortController()
        let active = DirectSocket()
        let connection = try await direct(active, signal: live.signal)
        let events = connection.events.makeAsyncIterator()
        live.abort(reason: "stop")
        await #expect(throws: AIAbortError.self) { try await events.next() }
        await connection.close()
        #expect(await active.closes == [1000])
    }

    @Test func multiplePendingReadsTerminateTogether() async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket)
        let iterator = connection.events.makeAsyncIterator()
        let reads = (0..<3).map { _ in Task { try await iterator.next() } }
        let metadata = AIDuplexWebSocketCloseMetadata(code: 1011, reason: "failed")
        socket.receive(.closed(metadata))
        for read in reads {
            await #expect(throws: AIRealtimeSessionError.unexpectedClosure(metadata)) { try await read.value }
        }
    }

    @Test func sessionVideoAndAbnormalClose() async throws {
        let socket = DirectSocket()
        let session = try await AIRealtimeSession.connectServer(model: DirectModel(), webSocketTransport: socket)
        socket.receive(.opened(protocol: nil))
        var events = session.makeAsyncIterator()
        #expect(try await events.next() == .opened(protocol: nil))
        try await session.appendVideoFrame(Data([0,1,2]), mediaType: "image/jpeg", eventID: "v1")
        guard case .text(let value) = await socket.writes.last else { Issue.record("Video missing"); return }
        #expect(try secureJSONParse(value) == ["frame": "AAEC", "mime": "image/jpeg", "id": "v1"])
        let metadata = AIDuplexWebSocketCloseMetadata(code: 1006, reason: "abnormal")
        socket.receive(.closed(metadata))
        await #expect(throws: AIRealtimeSessionError.unexpectedClosure(metadata)) { try await events.next() }
    }
}

extension RealtimeConnectionReleaseTests {
    private func waitForClose(_ socket: DirectSocket) async throws {
        for _ in 0..<500 {
            if await socket.closes == [1000] { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw AIRealtimeConnection.Failure.closeTimedOut
    }

    @Test(arguments: [true, false]) func bufferedFramesSurviveOverflow(_ byteBudget: Bool) async throws {
        let socket = DirectSocket()
        socket.receive(.opened(protocol: nil))
        let first = #"{"type":"accepted"}"#
        let connection = try await AI.connectRealtime(model: DirectModel(), webSocketTransport: socket,
            maxPendingEvents: byteBudget ? 3 : 1, maxPendingBytes: byteBudget ? first.utf16.count * 2 : 2048)
        socket.receive(.message(.text(first)))
        socket.receive(.message(.binary(Data("{}".utf8))))
        socket.receive(.message(.text(first)))
        try await waitForClose(socket)
        let iterator = connection.events.makeAsyncIterator()
        #expect(try await iterator.next() == .custom(rawType: "accepted", raw: ["type":"accepted"]))
        await #expect(throws: AIRealtimeConnection.Failure.incomingQueueFull) { try await iterator.next() }
    }

    @Test func earlyBreakCloses() async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket)
        socket.receive(.message(.text(#"{"type":"frame"}"#)))
        for try await event in connection.events {
            #expect(event == .custom(rawType: "frame", raw: ["type":"frame"]))
            break
        }
        try await waitForClose(socket)
    }

    @Test func failedCallbacksDoNotLoseEvents() async throws {
        let socket = DirectSocket()
        let connection = try await direct(socket)
        let events = DirectSocket()
        let errors = DirectSocket()
        for type in ["first","next"] { socket.receive(.message(.text("{\"type\":\"\(type)\"}"))) }
        socket.receive(.closed(.normalClosure))
        try await connection.events.consume { event in
            if case .custom(let type, _) = event { try await events.send(.text(type)) }
            throw AIRealtimeSessionError.closed
        } onError: { _ in
            try await errors.send(.text("error"))
            throw AIRealtimeSessionError.closed
        }
        #expect(await events.writes == [.text("first"), .text("next")])
        #expect(await errors.writes == [.text("error"), .text("error")])
    }
}
