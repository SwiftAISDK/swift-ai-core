import Foundation
import SwiftAIProvider
import SwiftAITransport

public extension AI {
    /// Waits for the server WebSocket and the startup write. Pass nil to start manually.
    static func connectRealtime(
        model: any AIRealtimeModelV4,
        sessionConfiguration: AIRealtimeSessionConfiguration? = .init(),
        intent: AIRealtimeSessionIntent = .conversation,
        webSocketTransport: any AIDuplexWebSocketTransport = URLSessionDuplexWebSocketTransport.shared,
        maxPendingEvents: Int = 512,
        maxPendingBytes: Int = 8 * 1024 * 1024,
        abortSignal: AIAbortSignal? = nil
    ) async throws -> AIRealtimeConnection {
        try Task.checkCancellation()
        try abortSignal?.throwIfAborted()
        guard maxPendingEvents > 0, maxPendingBytes > 0 else {
            throw AIError.invalidArgument(argument: "maxPending", message: "Realtime queue limits must be positive.")
        }
        guard model.capabilities?.connections?.contains(.serverWebSocket) != false else {
            throw AIError.invalidArgument(argument: "model", message: "The realtime model does not support server WebSocket connections.")
        }
        let config = try await model.getResolvedServerWebSocketConfig(intent: intent)
        guard let url = URL(string: config.url), ["ws", "wss"].contains(url.scheme), url.host != nil else {
            throw AIError.invalidURL(config.url)
        }
        try abortSignal?.throwIfAborted()
        let socket = try await webSocketTransport.connect(.init(url: url, headers: config.headers,
            protocols: config.protocols, abortSignal: abortSignal))
        let connection = AIRealtimeConnection(socket: socket, model: model, intent: intent, maxPendingEvents: maxPendingEvents, maxPendingBytes: maxPendingBytes)
        try await connection.start(sessionConfiguration, signal: abortSignal)
        return connection
    }
}

/// Direct connection for server-owned realtime WebSockets. The single consumer
/// receives provider events only. A terminal error follows any accepted frames.
public actor AIRealtimeConnection {
    public enum Failure: Error, Equatable, Sendable {
        case invalidJSON
        case closeTimedOut
        case alreadyIterated
        case incomingQueueFull
    }

    public struct Events: AsyncSequence, Sendable {
        public typealias Element = AIRealtimeServerEvent
        fileprivate let connection: AIRealtimeConnection
        /// Consume events sequentially. Handler errors never suppress subsequent events.
        public func consume(
            onEvent: @Sendable (Element) async throws -> Void,
            onError: @Sendable (Error) async throws -> Void
        ) async throws {
            for try await event in self {
                do { try await onEvent(event) }
                catch { try? await onError(error) }
            }
        }
        public func makeAsyncIterator() -> Iterator { Iterator(connection) }

        public final class Iterator: AsyncIteratorProtocol, Sendable {
            private let connection: AIRealtimeConnection
            private let id = UUID()
            fileprivate init(_ connection: AIRealtimeConnection) { self.connection = connection }

            public func next() async throws -> AIRealtimeServerEvent? {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await connection.next(id)
                } onCancel: { [connection, id] in
                    Task { await connection.stopReading(id) }
                }
            }

            deinit {
                let connection = connection, id = id
                Task { await connection.stopReading(id) }
            }
        }
    }

    public nonisolated var events: Events { Events(connection: self) }
    private let socket: any AIDuplexWebSocketConnection
    private let model: any AIRealtimeModelV4
    private let parser: AIRealtimeServerEventParser
    private let queue: AIRealtimeSendQueue
    private let opened = AIRealtimeReadyGate()
    private let stopped = AIRealtimeReadyGate()
    private let writable = AIRealtimeReadyGate()
    private var reader: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var registration: AIAbortHandlerRegistration?
    private var iterator: UUID?
    private var pending: [CheckedContinuation<AIRealtimeServerEvent?, Error>] = []
    private let maxPendingEvents: Int
    private let maxPendingBytes: Int
    private var bufferedBytes = 0
    private var buffer: ArraySlice<(event: AIRealtimeServerEvent, bytes: Int)> = []
    private var failure: (any Error)?
    private var closing = false
    private var ended = false
    private var started = false

    fileprivate init(socket: any AIDuplexWebSocketConnection, model: any AIRealtimeModelV4, intent: AIRealtimeSessionIntent,
                     maxPendingEvents: Int, maxPendingBytes: Int) {
        self.maxPendingEvents = maxPendingEvents
        self.maxPendingBytes = maxPendingBytes
        self.socket = socket
        self.model = model
        parser = model.createServerEventParser()
        queue = AIRealtimeSendQueue(model: model, connection: socket, readyGate: writable, intent: intent)
    }

    fileprivate func start(_ config: AIRealtimeSessionConfiguration?, signal: AIAbortSignal?) async throws {
        registration = signal?.addAbortHandler { [weak self, weak signal] reason in
            let error = AIAbortError(reason: reason, reasonName: signal?.reasonName)
            Task { await self?.finish(error, closeSocket: true) }
        }
        reader = Task { [weak self, socket] in
            do {
                for try await event in socket.events {
                    guard let self, !Task.isCancelled else { return }
                    try await self.receive(event, configuration: config)
                }
                await self?.socketEnded(.normalClosure)
            } catch { await self?.finish(error, closeSocket: true) }
        }
        try await withTaskCancellationHandler {
            try await opened.wait()
        } onCancel: {
            Task { await self.finish(CancellationError(), closeSocket: true) }
        }
    }

    deinit {
        registration?.cancel()
        reader?.cancel()
        timer?.cancel()
        if !ended { Task { [socket] in await socket.close(code: 1000, reason: nil) } }
    }

    public func send(_ event: AIRealtimeClientEvent) async throws {
        guard started && !closing && !ended else { throw AIRealtimeSessionError.closed }
        try await queue.send(event)
    }

    public func close(timeoutMilliseconds: UInt64 = 15_000) async {
        if !closing && !ended {
            closing = true
            if model.capabilities?.finalization == .sessionClose {
                let nanos = min(timeoutMilliseconds, UInt64.max / 1_000_000) * 1_000_000
                timer = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: nanos) } catch { return }
                    await self?.finish(Failure.closeTimedOut, closeSocket: true)
                }
                Task { [weak self, queue] in
                    do { try await queue.send(.sessionClose()) }
                    catch { await self?.finish(error, closeSocket: true) }
                }
            } else {
                await finish(nil, closeSocket: true)
            }
        }
        _ = try? await stopped.wait()
    }

    private func receive(_ event: AIDuplexWebSocketEvent, configuration: AIRealtimeSessionConfiguration?) async throws {
        guard !ended else { return }
        switch event {
        case .opened:
            guard !started else { return }
            await writable.succeed()
            if let configuration {
                let startup: AIRealtimeClientEvent = model.capabilities?.startup == .sessionStart
                    ? .sessionStart(configuration) : .sessionUpdate(configuration)
                try await queue.send(startup)
            }
            started = true
            await opened.succeed()
        case .message(let message):
            let text: String, bytes: Int
            switch message {
            case .text(let value): text = value; bytes = value.utf16.count * 2
            case .binary(let data): text = String(decoding: data, as: UTF8.self); bytes = data.count
            }
            guard bytes <= maxPendingBytes - bufferedBytes else { throw Failure.incomingQueueFull }
            guard let raw = try? secureJSONParse(text) else { throw Failure.invalidJSON }
            if let health = try await model.getHealthCheckResponse(raw) { try await queue.send(health) }
            guard !ended else { return }
            let events = parser(raw)
            guard events.count <= maxPendingEvents - buffer.count + pending.count else { throw Failure.incomingQueueFull }
            for (index, event) in events.enumerated() {
                await queue.receive(event)
                guard !ended else { return }
                if pending.isEmpty {
                    // Multiple events can retain the same raw frame. Release its byte charge with the last one.
                    let charge = index == events.count - 1 ? bytes : 0
                    buffer.append((event, charge))
                    bufferedBytes += charge
                }
                else { pending.removeFirst().resume(returning: event) }
            }
        case .closed(let metadata):
            await socketEnded(metadata)
        }
    }

    private func socketEnded(_ metadata: AIDuplexWebSocketCloseMetadata) async {
        let normal = metadata.code == 1000 || metadata.code == 1005 || (closing && model.capabilities?.finalization != .sessionClose)
        let error: AIRealtimeSessionError? = !normal ? .unexpectedClosure(metadata) : started ? nil : .connectionEndedBeforeOpening
        await finish(error, closeSocket: false)
    }

    private func next(_ id: UUID) async throws -> AIRealtimeServerEvent? {
        guard iterator == nil || iterator == id else { throw Failure.alreadyIterated }
        iterator = id
        try Task.checkCancellation()
        if let first = buffer.popFirst() {
            if buffer.isEmpty { buffer = [] }
            bufferedBytes -= first.bytes
            return first.event
        }
        if let failure { throw failure }
        if ended { return nil }
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }

    private func stopReading(_ id: UUID) async {
        guard iterator == id else { return }
        buffer = []
        bufferedBytes = 0
        await finish(nil, closeSocket: true)
    }

    private func finish(_ error: (any Error)?, closeSocket: Bool) async {
        guard !ended else { return }
        ended = true
        failure = error
        registration?.cancel()
        timer?.cancel()
        reader?.cancel()
        for waiter in pending {
            if let error { waiter.resume(throwing: error) }
            else { waiter.resume(returning: nil) }
        }
        pending.removeAll()
        await queue.close()
        await writable.fail(AIRealtimeSessionError.closed)
        if closeSocket { await socket.close(code: 1000, reason: nil) }
        if let error { await opened.fail(error) }
        await stopped.succeed()
    }
}
