import Foundation
import SwiftAIProvider
import SwiftAIProviderUtilities

/// A pull-based sequence returned by the streaming media façades.
public struct AIMediaPartStream<Element: Sendable>: AsyncSequence, Sendable {
    fileprivate let read: @Sendable () async throws -> Element?
    fileprivate let cancelOperation: @Sendable () -> Void

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let lease: MediaStreamIteratorLease<Element>
        public mutating func next() async throws -> Element? { try await lease.read() }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        .init(lease: MediaStreamIteratorLease(read: read, cancel: cancelOperation))
    }

    public func cancel() { cancelOperation() }
}

private final class MediaStreamIteratorLease<Element: Sendable> {
    let read: @Sendable () async throws -> Element?
    let cancel: @Sendable () -> Void

    init(read: @escaping @Sendable () async throws -> Element?, cancel: @escaping @Sendable () -> Void) {
        self.read = read
        self.cancel = cancel
    }

    deinit { cancel() }
}

struct MediaStreamSource<Part: Sendable>: Sendable {
    let stream: AsyncThrowingStream<Part, Error>
    let responseMetadata: AIResponseMetadata
    let cancel: @Sendable () -> Void
}

enum MediaStreamEvent<Finish: Sendable>: Sendable {
    case start([AIWarning])
    case responseMetadata(AIResponseMetadata)
    case error(any Error)
    case finish(Finish, hasOutput: Bool)
    case content(hasOutput: Bool = false)
}

struct MediaStreamSummary<Finish: Sendable>: Sendable {
    let finish: Finish
    let response: AIResponseMetadata
}

final class MediaStreamResultEngine<Part: Sendable, Finish: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let controller = AIAbortController()
    private let prepared = AIDelayedPromise<Bool>()
    private let final = AIDelayedPromise<MediaStreamSummary<Finish>>()
    private let initialWarnings = AIDelayedPromise<[AIWarning]>()
    private let input: AIStreamingAudioInput
    private let providerID: String
    private let modelID: String
    private let operation: String
    private let inspect: @Sendable (Part) -> MediaStreamEvent<Finish>
    private let missingResult: @Sendable (AIResponseMetadata, (any Error)?) -> any Error
    private let onFinish: (@Sendable (Finish, AIResponseMetadata, [AIWarning]) async -> Void)?
    private let onError: (@Sendable (any Error) async -> Void)?
    private var raw: MediaStreamSource<Part>?
    private var iterator: AsyncThrowingStream<Part, Error>.Iterator?
    private var setupTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?
    private var pendingRead: AIDelayedPromise<Part?>?
    private var abort: AIAbortHandlerRegistration?
    private var owned = false
    private var reading = false
    private var ended = false
    private var terminalError: (any Error)?
    private var hasOutput = false
    private var lastError: (any Error)?
    private var response: AIResponseMetadata

    init(
        operation: String, providerID: String, modelID: String, input: AIStreamingAudioInput, abortSignal: AIAbortSignal?,
        connect: @escaping @Sendable (AIAbortSignal) async throws -> MediaStreamSource<Part>,
        inspect: @escaping @Sendable (Part) -> MediaStreamEvent<Finish>,
        missingResult: @escaping @Sendable (AIResponseMetadata, (any Error)?) -> any Error,
        onFinish: (@Sendable (Finish, AIResponseMetadata, [AIWarning]) async -> Void)? = nil,
        onError: (@Sendable (any Error) async -> Void)? = nil
    ) {
        self.input = input
        self.providerID = providerID
        self.modelID = modelID
        self.operation = operation
        self.inspect = inspect
        self.missingResult = missingResult
        self.onFinish = onFinish
        self.onError = onError
        response = .init(timestamp: Date(), modelID: modelID)
        let registration = abortSignal?.addAbortHandler { [weak self, weak abortSignal] reason in
            self?.end(AIAbortError(reason: reason, reasonName: abortSignal?.reasonName))
        }
        lock.withLock {
            guard !ended else { registration?.cancel(); return }
            abort = registration
            let signal = controller.signal
            setupTask = Task { [weak self] in
                do {
                    try signal.throwIfAborted()
                    let result = try await connect(signal)
                    guard let self else { result.cancel(); return }
                    let active = lock.withLock {
                        guard !ended else { return false }
                        raw = result
                        iterator = result.stream.makeAsyncIterator()
                        updateResponse(result.responseMetadata)
                        prepared.resolve(true)
                        return true
                    }
                    if !active { result.cancel() }
                } catch { self?.end(error) }
            }
        }
    }

    deinit { cancel() }

    func stream() throws -> AIMediaPartStream<Part> {
        try claimStream()
        return AIMediaPartStream(read: { try await self.next() }, cancelOperation: { self.cancel() })
    }

    private func claimStream() throws {
        try lock.withLock {
            guard !owned else {
                throw AIError.invalidArgument(argument: "fullStream", message: "\(operation) has one stream consumer.")
            }
            owned = true
        }
    }

    private func drainIfUnclaimed() {
        if (try? claimStream()) != nil {
            Task { do { while try await self.next() != nil {} } catch {} }
        }
    }

    func summary() async throws -> MediaStreamSummary<Finish> {
        drainIfUnclaimed()
        return try await final.value()
    }

    func warnings() async throws -> [AIWarning] {
        drainIfUnclaimed()
        return try await initialWarnings.value()
    }

    func next() async throws -> Part? {
        try lock.withLock {
            guard !reading else {
                throw AIError.invalidArgument(argument: "fullStream", message: "\(operation) does not support concurrent stream reads.")
            }
            reading = true
        }
        defer { lock.withLock { reading = false } }
        return try await withTaskCancellationHandler {
            _ = try await prepared.value()
            while let part = try await readPart() {
                switch inspect(part) {
                case let .start(warnings):
                    resolveWarnings(warnings)
                    await AIWarningLogging.logWarnings(warnings, providerID: providerID, modelID: modelID)
                case let .responseMetadata(metadata):
                    lock.withLock { updateResponse(metadata) }
                case let .error(error):
                    lock.withLock { lastError = error }
                    return part
                case let .finish(finish, finishHasOutput):
                    resolveWarnings([])
                    let completion = lock.withLock { () -> Result<MediaStreamSummary<Finish>?, any Error> in
                        guard !ended, final.isPending else { return .success(nil) }
                        guard finishHasOutput || hasOutput else { return .failure(missingResult(response, lastError)) }
                        let summary = MediaStreamSummary(finish: finish, response: response)
                        final.resolve(summary)
                        return .success(summary)
                    }
                    switch completion {
                    case let .failure(error):
                        end(error)
                        throw error
                    case let .success(summary?):
                        guard let onFinish else { continue }
                        await onFinish(finish, summary.response, (try? await initialWarnings.value()) ?? [])
                    case .success(nil):
                        break
                    }
                case let .content(partHasOutput):
                    if partHasOutput { lock.withLock { hasOutput = true } }
                    return part
                }
            }
            let error = lock.withLock { terminalError ?? (final.isPending ? missingResult(response, lastError) : nil) }
            end(error)
            if let error { throw error }
            return nil
        } onCancel: { self.cancel() }
    }

    private func readPart() async throws -> Part? {
        let pending = AIDelayedPromise<Part?>()
        let active = try lock.withLock {
            if let terminalError { throw terminalError }
            guard !ended, let current = iterator else { return false }
            iterator = nil
            pendingRead = pending
            readerTask = Task { [self] in
                var current = current
                do {
                    let part = try await current.next()
                    lock.withLock {
                        guard !ended else { return }
                        iterator = current
                        pendingRead = nil
                        readerTask = nil
                        pending.resolve(part)
                    }
                } catch { end(error) }
            }
            return true
        }
        return active ? try await pending.value() : nil
    }

    private func resolveWarnings(_ warnings: [AIWarning]) {
        lock.withLock { if !ended && initialWarnings.isPending { initialWarnings.resolve(warnings) } }
    }

    private func updateResponse(_ update: AIResponseMetadata) {
        response.timestamp = update.timestamp ?? response.timestamp
        response.modelID = update.modelID ?? response.modelID
        response.headers.merge(update.headers) { _, latest in latest }
        response.body = update.body ?? response.body
    }

    func cancel() { end(AIAbortError(reason: "\(operation) stream was cancelled.")) }

    private func end(_ error: (any Error)?) {
        let cleanup = lock.withLock { () -> (MediaStreamSource<Part>?, Task<Void, Never>?, Task<Void, Never>?, AIAbortHandlerRegistration?, AIDelayedPromise<Part?>?)? in
            guard !ended else { return nil }
            ended = true
            terminalError = error
            let cleanup = (raw, setupTask, readerTask, abort, pendingRead)
            raw = nil
            setupTask = nil
            readerTask = nil
            abort = nil
            pendingRead = nil
            iterator = nil
            return cleanup
        }
        guard let (raw, setup, reader, abort, pending) = cleanup else { return }
        abort?.cancel()
        guard let error else { return }
        controller.abort(reason: String(describing: error))
        if raw == nil { input.cancelFromConsumer() }
        raw?.cancel()
        setup?.cancel()
        reader?.cancel()
        pending?.reject(error)
        if prepared.isPending { prepared.reject(error) }
        if final.isPending {
            final.reject(error)
            if let onError { Task { await onError(error) } }
        }
        if initialWarnings.isPending { initialWarnings.reject(error) }
    }
}
