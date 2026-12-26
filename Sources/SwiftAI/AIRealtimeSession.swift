import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities


public enum AIRealtimeSessionError:
    Error,
    Equatable,
    Hashable,
    CustomStringConvertible,
    Sendable {
    case closed
    case connectionEndedBeforeOpening
    case unexpectedClosure(AIDuplexWebSocketCloseMetadata)

    public var description: String {
        switch self {
        case .closed:
            return "The realtime session is closed."
        case .connectionEndedBeforeOpening:
            return "The realtime WebSocket ended before it opened."
        case let .unexpectedClosure(metadata):
            let suffix = metadata.reason.map { ": " + $0 } ?? ""
            return "Realtime WebSocket closed unexpectedly (code "
                + String(metadata.code) + suffix + ")"
        }
    }
}

/// Connection lifecycle and normalized provider events from a realtime model.
public enum AIRealtimeSessionEvent: Equatable, Sendable {
    case opened(protocol: String?)
    case server(AIRealtimeServerEvent)
    case closed(AIDuplexWebSocketCloseMetadata)
}

/// A connected, provider-neutral realtime V4 session.
public final class AIRealtimeSession:
    AsyncSequence,
    @unchecked Sendable {
    public typealias Element = AIRealtimeSessionEvent
    public typealias AsyncIterator =
        AsyncThrowingStream<AIRealtimeSessionEvent, Error>.Iterator

    public let providerID: String
    public let modelID: String
    public let clientSecretExpiresAt: Int?
    public let events: AsyncThrowingStream<AIRealtimeSessionEvent, Error>

    private typealias Continuation =
        AsyncThrowingStream<AIRealtimeSessionEvent, Error>.Continuation

    private let model: any AIRealtimeModelV4
    private let intent: AIRealtimeSessionIntent
    private let configuration: AIRealtimeSessionConfiguration
    private let connection: any AIDuplexWebSocketConnection
    private let abortSignal: AIAbortSignal?
    private let continuation: Continuation
    private let readyGate = AIRealtimeReadyGate()
    private let finalizationGate = AIRealtimeReadyGate()
    private let sendQueue: AIRealtimeSendQueue
    private let parseServerEvent: AIRealtimeServerEventParser

    private let lock = NSLock()
    private var eventTask: Task<Void, Never>?
    private var abortRegistration: AIAbortHandlerRegistration?
    private var opened = false
    private var ready = false
    private var closeStarted = false
    private var finalizationConfirmed = false
    private var requestedCloseMetadata: AIDuplexWebSocketCloseMetadata?
    private var completed = false

    private static let gracefulCloseTimeoutNanoseconds: UInt64 =
        15_000_000_000

    private init(
        model: any AIRealtimeModelV4,
        configuration: AIRealtimeSessionConfiguration,
        clientSecretExpiresAt: Int?,
        connection: any AIDuplexWebSocketConnection,
        abortSignal: AIAbortSignal?,
        intent: AIRealtimeSessionIntent = .conversation
    ) {
        self.intent = intent
        self.model = model
        self.providerID = model.providerID
        self.modelID = model.modelID
        self.configuration = configuration
        self.clientSecretExpiresAt = clientSecretExpiresAt
        self.connection = connection
        self.abortSignal = abortSignal
        self.parseServerEvent = model.createServerEventParser()

        let pair = AsyncThrowingStream<AIRealtimeSessionEvent, Error>
            .makeStream()
        self.events = pair.stream
        self.continuation = pair.continuation
        self.sendQueue = AIRealtimeSendQueue(
            model: model,
            connection: connection,
            readyGate: readyGate,
            intent: intent
        )

        pair.continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                self?.cancelFromConsumer()
            }
        }
        self.abortRegistration = abortSignal?.addAbortHandler {
            [weak self, weak signal = abortSignal] reason in
            self?.abort(AIAbortError(
                reason: reason,
                reasonName: signal?.reasonName
            ))
        }

        let eventTask = Task { [weak self] in
            guard let self else { return }
            await self.consumeConnectionEvents()
        }
        self.eventTask = eventTask
    }

    /// Creates an ephemeral secret and connects its provider WebSocket.
    public static func connect(
        model: any AIRealtimeModelV4,
        sessionConfiguration: AIRealtimeSessionConfiguration = .init(),
        clientSecretOptions: AIRealtimeClientSecretOptions = .init(),
        webSocketTransport: any AIDuplexWebSocketTransport =
            URLSessionDuplexWebSocketTransport.shared,
        abortSignal: AIAbortSignal? = nil
    ) async throws -> AIRealtimeSession {
        let connections = model.capabilities?.connections
            ?? [.clientSecretWebSocket]
        if connections.contains(.serverWebSocket),
           !connections.contains(.clientSecretWebSocket) {
            return try await connectServer(
                model: model,
                sessionConfiguration: sessionConfiguration,
                webSocketTransport: webSocketTransport,
                abortSignal: abortSignal ?? clientSecretOptions.abortSignal
            )
        }
        guard connections.contains(.clientSecretWebSocket) else {
            throw AIError.invalidArgument(
                argument: "model",
                message: "The realtime model does not support client-secret WebSocket connections."
            )
        }
        var secretOptions = clientSecretOptions
        if secretOptions.abortSignal == nil {
            secretOptions.abortSignal = abortSignal
        }
        if secretOptions.sessionConfig == nil {
            secretOptions.sessionConfig = sessionConfiguration
        }
        let clientSecret = try await model.doCreateClientSecret(secretOptions)
        return try await connect(
            model: model,
            clientSecret: clientSecret,
            sessionConfiguration: sessionConfiguration,
            webSocketTransport: webSocketTransport,
            abortSignal: abortSignal ?? clientSecretOptions.abortSignal
        )
    }

    /// Connects with an already-created ephemeral secret.
    public static func connect(
        model: any AIRealtimeModelV4,
        clientSecret: AIRealtimeClientSecretResult,
        sessionConfiguration: AIRealtimeSessionConfiguration = .init(),
        webSocketTransport: any AIDuplexWebSocketTransport =
            URLSessionDuplexWebSocketTransport.shared,
        abortSignal: AIAbortSignal? = nil
    ) async throws -> AIRealtimeSession {
        try abortSignal?.throwIfAborted()
        let socketConfig = try model.getValidatedWebSocketConfig(
            token: clientSecret.token,
            url: clientSecret.url
        )
        return try await connect(
            model: model,
            socketConfig: socketConfig,
            sessionConfiguration: sessionConfiguration,
            clientSecretExpiresAt: clientSecret.expiresAt,
            webSocketTransport: webSocketTransport,
            abortSignal: abortSignal
        )
    }

    /// Connects directly from a trusted process with provider credentials.
    /// Preserves the exact public selector released in core 1.2.0.
    public static func connectServer(
        model: any AIRealtimeModelV4,
        sessionConfiguration: AIRealtimeSessionConfiguration = .init(),
        webSocketTransport: any AIDuplexWebSocketTransport =
            URLSessionDuplexWebSocketTransport.shared,
        abortSignal: AIAbortSignal? = nil
    ) async throws -> AIRealtimeSession {
        try await Self.connectServer(model: model, sessionConfiguration: sessionConfiguration, webSocketTransport: webSocketTransport, abortSignal: abortSignal, intent: .conversation)
    }

    public static func connectServer(
        model: any AIRealtimeModelV4,
        sessionConfiguration: AIRealtimeSessionConfiguration = .init(),
        webSocketTransport: any AIDuplexWebSocketTransport =
            URLSessionDuplexWebSocketTransport.shared,
        abortSignal: AIAbortSignal? = nil,
        intent: AIRealtimeSessionIntent
    ) async throws -> AIRealtimeSession {
        try abortSignal?.throwIfAborted()
        let capabilities = model.capabilities
        guard capabilities?.connections?.contains(.serverWebSocket) == true,
              capabilities?.transports.contains(.webSocket) == true else {
            throw AIError.invalidArgument(
                argument: "model",
                message: "The realtime model does not support server WebSocket connections."
            )
        }
        return try await connect(
            model: model,
            socketConfig: try await model.getResolvedServerWebSocketConfig(intent: intent),
            sessionConfiguration: sessionConfiguration,
            clientSecretExpiresAt: nil,
            webSocketTransport: webSocketTransport,
            abortSignal: abortSignal,
            intent: intent
        )
    }

    private static func connect(
        model: any AIRealtimeModelV4,
        socketConfig: AIRealtimeWebSocketConfiguration,
        sessionConfiguration: AIRealtimeSessionConfiguration,
        clientSecretExpiresAt: Int?,
        webSocketTransport: any AIDuplexWebSocketTransport,
        abortSignal: AIAbortSignal?,
        intent: AIRealtimeSessionIntent = .conversation
    ) async throws -> AIRealtimeSession {
        guard let url = URL(string: socketConfig.url) else {
            throw AIError.invalidURL(socketConfig.url)
        }
        let connection = try await webSocketTransport.connect(
            AIDuplexWebSocketRequest(
                url: url,
                headers: socketConfig.headers,
                protocols: socketConfig.protocols,
                abortSignal: abortSignal
            )
        )
        return AIRealtimeSession(
            model: model,
            configuration: sessionConfiguration,
            clientSecretExpiresAt: clientSecretExpiresAt,
            connection: connection,
            abortSignal: abortSignal,
            intent: intent
        )
    }

    public func makeAsyncIterator() -> AsyncIterator {
        events.makeAsyncIterator()
    }

    /// Sends a normalized client event after the connection is ready.
    public func send(_ event: AIRealtimeClientEvent) async throws {
        guard acceptsSubmissions else {
            throw AIRealtimeSessionError.closed
        }
        try await sendQueue.send(event)
    }

    public func appendAudio(_ audio: Data) async throws {
        try await appendAudio(base64: audio.base64EncodedString())
    }

    public func appendAudio(base64: String) async throws {
        try await send(.inputAudioAppend(audio: base64))
    }

    public func appendVideoFrame(_ frame: Data, mediaType: String, eventID: String? = nil) async throws {
        try await send(.inputVideoAppend(frame: frame.base64EncodedString(), mediaType: mediaType, eventID: eventID))
    }

    public func commitAudio() async throws {
        try await send(.inputAudioCommit)
    }

    public func clearAudio() async throws {
        try await send(.inputAudioClear)
    }

    public func sendText(_ text: String) async throws {
        try await send(.conversationItemCreate(.textMessage(text: text)))
    }

    public func sendAudioMessage(_ audio: Data) async throws {
        try await send(.conversationItemCreate(.audioMessage(
            audio: audio.base64EncodedString()
        )))
    }

    public func sendFunctionCallOutput(
        callID: String,
        name: String? = nil,
        output: String
    ) async throws {
        try await send(.conversationItemCreate(.functionCallOutput(
            callID: callID,
            name: name,
            output: output
        )))
    }

    public func createResponse(
        options: AIRealtimeResponseOptions? = nil
    ) async throws {
        try await send(.responseCreate(options: options))
    }

    public func cancelResponse() async throws {
        try await send(.responseCancel)
    }

    public func muteInput(eventID: String? = nil) async throws {
        try await send(.inputAudioMute(eventID: eventID))
    }

    public func unmuteInput(eventID: String? = nil) async throws {
        try await send(.inputAudioUnmute(eventID: eventID))
    }

    public func appendContext(
        _ content: String,
        delegationID: String?,
        eventID: String? = nil,
        providerOptions: [String: JSONValue]? = nil
    ) async throws {
        try await send(.contextAppend(
            content: content,
            delegationID: delegationID,
            eventID: eventID,
            providerOptions: providerOptions
        ))
    }

    /// Closes the duplex connection and completes the lifecycle stream.
    public func close(
        code: Int = AIDuplexWebSocketCloseMetadata.normalClosure.code,
        reason: String? = nil
    ) async {
        await closeImpl(code: code, reason: reason, eventID: nil)
    }

    /// Closes a continuous session with an event ID for provider correlation.
    public func close(
        code: Int = AIDuplexWebSocketCloseMetadata.normalClosure.code,
        reason: String? = nil,
        eventID: String
    ) async {
        await closeImpl(code: code, reason: reason, eventID: eventID)
    }

    private func closeImpl(
        code: Int,
        reason: String?,
        eventID: String?
    ) async {
        let metadata = AIDuplexWebSocketCloseMetadata(
            code: code,
            reason: reason
        )
        if model.capabilities?.finalization == .sessionClose,
           hasOpened,
           isReady,
           !isCompleted {
            guard beginGracefulClose(metadata: metadata) else {
                _ = try? await finalizationGate.wait()
                return
            }
            let sender = Task { [weak self, sendQueue] in
                do { try await sendQueue.send(.sessionClose(eventID: eventID)) }
                catch { self?.fail(error) }
            }
            let timeout = Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: Self.gracefulCloseTimeoutNanoseconds
                )
                guard !Task.isCancelled else { return }
                self?.fail(AIRealtimeConnection.Failure.closeTimedOut)
            }
            _ = try? await finalizationGate.wait()
            timeout.cancel()
            sender.cancel()
            return
        }
        guard beginCompletion() else {
            _ = try? await finalizationGate.wait()
            return
        }
        await sendQueue.close()
        await readyGate.fail(AIRealtimeSessionError.closed)
        let reasonData = reason.map { Data($0.utf8) }
        await connection.close(code: code, reason: reasonData)
        continuation.yield(.closed(metadata))
        continuation.finish()
        await finalizationGate.succeed()
        cleanupAfterCompletion(cancelEventTask: true)
    }

    public func cancel(reason: String? = nil) async {
        await close(reason: reason)
    }

    private func consumeConnectionEvents() async {
        do {
            for try await event in connection.events {
                if isCompleted { return }
                switch event {
                case let .opened(selectedProtocol):
                    markOpened()
                    do {
                        try await sendSessionConfiguration()
                    } catch {
                        fail(error)
                        return
                    }
                    continuation.yield(.opened(protocol: selectedProtocol))

                case let .message(message):
                    guard let raw = parseJSON(message) else { continue }
                    do {
                        if let response = try await model
                            .getHealthCheckResponse(raw) {
                            try await sendQueue.send(response)
                        }
                    } catch {
                        fail(error)
                        return
                    }
                    var receivedSessionClosed = false
                    for normalized in parseServerEvent(raw) {
                        await sendQueue.receive(normalized)
                        if case let .sessionStarted(_, delegationMode, _) =
                            normalized {
                            if delegationMode == .provider {
                                fail(AIError.invalidArgument(
                                    argument: "delegationMode",
                                    message: "This realtime runtime supports client delegation only."
                                ))
                                return
                            }
                            markReady()
                            await readyGate.succeed()
                        }
                        continuation.yield(.server(normalized))
                        if case .sessionClosed = normalized {
                            markFinalizationConfirmed()
                            receivedSessionClosed = true
                        }
                    }
                    if receivedSessionClosed {
                        let metadata = closeMetadata
                            ?? AIDuplexWebSocketCloseMetadata.normalClosure
                        await complete(with: metadata, closeTransport: true)
                        return
                    }

                case let .closed(metadata):
                    if !hasOpened {
                        fail(AIRealtimeSessionError.connectionEndedBeforeOpening, closeTransport: false)
                    } else if ![1000, 1001, 1005].contains(metadata.code) ||
                              (requiresConfirmedFinalization && !isFinalizationConfirmed) {
                        fail(
                            AIRealtimeSessionError
                                .unexpectedClosure(metadata),
                            closeTransport: false
                        )
                    } else {
                        await complete(with: metadata)
                    }
                    return
                }
            }

            if !isCompleted {
                if hasOpened {
                    if requiresConfirmedFinalization,
                       !isFinalizationConfirmed {
                        fail(
                            AIRealtimeSessionError.unexpectedClosure(
                                .normalClosure
                            ),
                            closeTransport: false
                        )
                    } else {
                        await complete(with: .normalClosure)
                    }
                } else {
                    fail(
                        AIRealtimeSessionError.connectionEndedBeforeOpening,
                        closeTransport: false
                    )
                }
            }
        } catch {
            if let abortSignal, abortSignal.isAborted {
                fail(AIAbortError(
                    reason: abortSignal.reason,
                    reasonName: abortSignal.reasonName
                ))
            } else if !(error is CancellationError), !isCompleted {
                fail(error)
            }
        }
    }

    private func sendSessionConfiguration() async throws {
        let startup = model.capabilities?.startup ?? .sessionUpdate
        let event: AIRealtimeClientEvent = startup == .sessionStart
            ? .sessionStart(configuration)
            : .sessionUpdate(configuration)
        guard let wireMessage = try await model.serializeClientEvent(
            event, intent: intent
        ) else {
            if startup == .sessionUpdate {
                markReady()
                await readyGate.succeed()
            }
            return
        }
        do {
            try await sendWireDirectly(wireMessage)
            if startup == .sessionUpdate {
                markReady()
                await readyGate.succeed()
            }
        } catch {
            await readyGate.fail(error)
            throw error
        }
    }

    private func sendWireDirectly(
        _ message: AIRealtimeWireMessage
    ) async throws {
        switch message {
        case let .json(raw):
            let data = try JSONEncoder().encode(raw)
            guard let text = String(data: data, encoding: .utf8) else {
                throw AIError.invalidArgument(
                    argument: "event",
                    message: "Could not encode the realtime event as UTF-8."
                )
            }
            try await connection.send(.text(text))
        case let .text(text):
            try await connection.send(.text(text))
        case let .binary(data):
            try await connection.send(.binary(data))
        }
    }

    private func parseJSON(
        _ message: AIDuplexWebSocketMessage
    ) -> JSONValue? {
        let data: Data
        switch message {
        case let .text(text):
            data = Data(text.utf8)
        case let .binary(binary):
            data = binary
        }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func complete(
        with metadata: AIDuplexWebSocketCloseMetadata,
        closeTransport: Bool = false
    ) async {
        guard beginCompletion() else { return }
        await sendQueue.close()
        await readyGate.fail(AIRealtimeSessionError.closed)
        if closeTransport {
            await connection.close(
                code: metadata.code,
                reason: metadata.reason.map { Data($0.utf8) }
            )
        }
        continuation.yield(.closed(metadata))
        continuation.finish()
        await finalizationGate.succeed()
        cleanupAfterCompletion(cancelEventTask: false)
    }

    private func fail(
        _ error: Error,
        closeTransport: Bool = true
    ) {
        guard beginCompletion() else { return }
        Task {
            await sendQueue.close()
            await readyGate.fail(error)
            await finalizationGate.fail(error)
            if closeTransport {
                await connection.close(code: 1011, reason: nil)
            }
        }
        continuation.finish(throwing: error)
        cleanupAfterCompletion(cancelEventTask: true)
    }

    private func abort(_ error: AIAbortError) {
        fail(error)
    }

    private func cancelFromConsumer() {
        guard beginCompletion() else { return }
        Task {
            await sendQueue.close()
            await readyGate.fail(CancellationError())
            await finalizationGate.fail(CancellationError())
            await connection.close(code: 1000, reason: nil)
        }
        cleanupAfterCompletion(cancelEventTask: true)
    }

    private func markOpened() {
        lock.lock()
        opened = true
        lock.unlock()
    }

    private func markReady() {
        lock.lock()
        ready = true
        lock.unlock()
    }

    private func beginGracefulClose(
        metadata: AIDuplexWebSocketCloseMetadata
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed, !closeStarted else { return false }
        closeStarted = true
        requestedCloseMetadata = metadata
        return true
    }

    private func markFinalizationConfirmed() {
        lock.lock()
        finalizationConfirmed = true
        lock.unlock()
    }

    private var hasOpened: Bool {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }

    private var acceptsSubmissions: Bool {
        lock.lock()
        defer { lock.unlock() }
        let requiresReady = model.capabilities?.startup == .sessionStart
        return !completed && !closeStarted && (!requiresReady || ready)
    }

    private var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    private var requiresConfirmedFinalization: Bool {
        model.capabilities?.finalization == .sessionClose && hasOpened
    }

    private var isFinalizationConfirmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finalizationConfirmed
    }

    private var closeMetadata: AIDuplexWebSocketCloseMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return requestedCloseMetadata
    }

    private var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    private func beginCompletion() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }

    private func cleanupAfterCompletion(cancelEventTask: Bool) {
        lock.lock()
        let eventTask = self.eventTask
        self.eventTask = nil
        let registration = abortRegistration
        abortRegistration = nil
        lock.unlock()

        registration?.cancel()
        if cancelEventTask {
            eventTask?.cancel()
        }
    }
}

actor AIRealtimeReadyGate {
    private var result: Result<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        if let result {
            return try result.get()
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func succeed() {
        resolve(.success(()))
    }

    func fail(_ error: Error) {
        resolve(.failure(error))
    }

    private func resolve(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let waiters = self.waiters
        self.waiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }
}

actor AIRealtimeSendQueue {
    private let intent: AIRealtimeSessionIntent
    private let model: any AIRealtimeModelV4
    private let connection: any AIDuplexWebSocketConnection
    private let readyGate: AIRealtimeReadyGate
    private let maximumPending: Int
    private var tail: (id: UUID, task: Task<Void, Error>)?
    private var pending: [UUID: Task<Void, Error>] = [:]
    private var commands = AIRealtimeCommandTracker()
    private var closed = false

    init(
        model: any AIRealtimeModelV4,
        connection: any AIDuplexWebSocketConnection,
        readyGate: AIRealtimeReadyGate,
        intent: AIRealtimeSessionIntent,
        maximumPending: Int = 512
    ) {
        self.intent = intent
        self.model = model
        self.connection = connection
        self.readyGate = readyGate
        self.maximumPending = maximumPending
    }

    func receive(_ event: AIRealtimeServerEvent) { commands.receive(event) }

    func send(_ event: AIRealtimeClientEvent) async throws {
        guard !closed else { throw AIRealtimeSessionError.closed }
        let tracked = try commands.begin(event)
        do {
            try await enqueue { [model, intent, connection] in
                if let message = try await model.serializeClientEvent(event, intent: intent) {
                    try Task.checkCancellation()
                    try await sendRealtimeWireMessage(message, over: connection)
                }
            }
            if let tracked, !tracked.waits { commands.complete(tracked.id) }
        } catch {
            if let tracked { commands.complete(tracked.id) }
            throw error
        }
    }

    func send(_ message: AIRealtimeWireMessage) async throws {
        try await enqueue { [connection] in
            try await sendRealtimeWireMessage(message, over: connection)
        }
    }

    private func enqueue(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        guard !closed else { throw AIRealtimeSessionError.closed }
        guard pending.count < maximumPending else {
            throw AIError.invalidArgument(argument: "event", message: "Realtime outgoing queue is full.")
        }
        try Task.checkCancellation()
        let id = UUID()
        let previous = tail?.task
        let readyGate = self.readyGate
        let task = Task {
            // Wait for the previous write even if its caller saw a failure.
            _ = await previous?.result
            try Task.checkCancellation()
            try await readyGate.wait()
            try Task.checkCancellation()
            try await operation()
        }
        pending[id] = task
        tail = (id, task)
        defer {
            pending[id] = nil
            if tail?.id == id { tail = nil }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func close() {
        closed = true
        for task in pending.values { task.cancel() }
        tail = nil
    }
}

private func sendRealtimeWireMessage(
    _ message: AIRealtimeWireMessage,
    over connection: any AIDuplexWebSocketConnection
) async throws {
    switch message {
    case let .json(raw):
        let data = try JSONEncoder().encode(raw)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AIError.invalidArgument(
                argument: "event",
                message: "Could not encode the realtime event as UTF-8."
            )
        }
        try await connection.send(.text(text))
    case let .text(text):
        try await connection.send(.text(text))
    case let .binary(data):
        try await connection.send(.binary(data))
    }
}

/// Protect unresolved IDs independently of the bounded history of completed commands.
struct AIRealtimeCommandTracker {
    private var pending = Set<String>()
    private var recent = Set<String>()
    private var history: [String] = []
    private var offset = 0

    mutating func begin(_ command: AIRealtimeClientEvent) throws -> (id: String, waits: Bool)? {
        let candidate: String?
        let waits: Bool
        switch command {
        case let .sessionUpdateWithEventID(_, id): candidate = id; waits = true
        case let .inputAudioMute(id), let .inputAudioUnmute(id), let .contextAppend(_, _, id, _):
            candidate = id; waits = true
        case let .sessionStart(_, id), let .sessionClose(id), let .inputVideoAppend(_, _, id):
            candidate = id; waits = false
        case let .inputAudioAppendWithEventID(_, id): candidate = id; waits = false
        default: return nil
        }
        guard let id = candidate else { return nil }
        guard !pending.contains(id), !recent.contains(id) else {
            throw AIError.invalidArgument(argument: "eventID", message: "Realtime command ID was already used. Retry with a fresh eventId.")
        }
        guard pending.count < 512 else {
            throw AIError.invalidArgument(argument: "eventID", message: "Too many pending realtime commands.")
        }
        pending.insert(id)
        return (id, waits)
    }

    mutating func receive(_ event: AIRealtimeServerEvent) {
        switch event {
        case let .commandAcknowledged(_, id?, _), let .correlatedError(_, _, id, _): complete(id)
        default: break
        }
    }

    mutating func complete(_ id: String) {
        guard pending.remove(id) != nil else { return }
        if history.count == 4096 {
            recent.remove(history[offset])
            history[offset] = id
            offset = (offset + 1) % history.count
        } else { history.append(id) }
        recent.insert(id)
    }
}
