import Foundation
import SwiftAIProvider

/// Replay retains all parts for independent readers. Minimal uses a single
/// pull-based projection and keeps completion metadata separately.
public enum AITextStreamRetention: Sendable { case replay, minimal }
public enum AITextStreamReadError: Error, Equatable, Sendable { case alreadyConsumed, unavailableWithMinimalRetention }

typealias TextPartSequence = AsyncThrowingStream<LanguageStreamPart, Error>

/// Only one task ever reads the original model stream. Registration, replay
/// and publication share a lock so a new subscriber cannot miss a part.
final class TextStreamDistribution: @unchecked Sendable {
    private let lock = NSLock()
    private var history: [LanguageStreamPart] = []
    private var readers: [UUID: TextPartSequence.Continuation] = [:]
    private var terminal: Result<Void, Error>?
    private var claimed = false
    private let channel: TextPartRendezvous?

    init(retention: AITextStreamRetention) {
        channel = retention == .minimal ? TextPartRendezvous() : nil
    }

    var supportsReplay: Bool { channel == nil }

    func stream() -> TextPartSequence {
        if let channel {
            let available = lock.withLock {
                if claimed { return false }
                claimed = true
                return true
            }
            guard available else { return .init { $0.finish(throwing: AITextStreamReadError.alreadyConsumed) } }
            let lease = TextReaderLease(channel)
            return .init(unfolding: { [lease] in try await lease.read() })
        }
        let id = UUID()
        let (stream, continuation) = TextPartSequence.makeStream()
        let end = lock.withLock {
            for part in history { continuation.yield(part) }
            if terminal == nil { readers[id] = continuation }
            return terminal
        }
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        if let end { complete(continuation, with: end) }
        return stream
    }

    private func remove(_ id: UUID) { lock.withLock { readers[id] = nil } }

    func publish(_ part: LanguageStreamPart) async throws {
        if let channel { return try await channel.write(part) }
        let active = lock.withLock {
            history.append(part)
            return Array(readers.values)
        }
        for reader in active { reader.yield(part) }
    }

    func finish(_ result: Result<Void, Error>) async {
        if let channel { await channel.finish(result); return }
        let active = lock.withLock {
            terminal = result
            defer { readers.removeAll() }
            return Array(readers.values)
        }
        for reader in active { complete(reader, with: result) }
    }

    private func complete(_ reader: TextPartSequence.Continuation, with result: Result<Void, Error>) {
        switch result {
        case .success: reader.finish()
        case .failure(let error): reader.finish(throwing: error)
        }
    }

    func abort(reason: String?) {
        if let channel { Task { await channel.finish(.failure(AIAbortError(reason: reason))) } }
    }

    func abandonUnclaimed() {
        if let channel, !lock.withLock({ claimed }) { Task { await channel.cancel() } }
    }

    func bindCancellation(_ cancel: @escaping @Sendable () -> Void) {
        if let channel { Task { await channel.bindCancellation(cancel) } }
    }
}

final class TextStreamOwner: Sendable {
    private let distribution: TextStreamDistribution
    init(_ distribution: TextStreamDistribution) { self.distribution = distribution }
    deinit { distribution.abandonUnclaimed() }
}

private final class TextReaderLease: Sendable {
    let channel: TextPartRendezvous
    init(_ channel: TextPartRendezvous) { self.channel = channel }
    func read() async throws -> LanguageStreamPart? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await channel.read()
        } onCancel: { [channel] in Task { await channel.cancel() } }
    }
    deinit { Task { [channel] in await channel.cancel() } }
}

private actor TextPartRendezvous {
    private var pending: (LanguageStreamPart, CheckedContinuation<Void, Error>)?
    private var reader: CheckedContinuation<LanguageStreamPart?, Error>?
    private var end: Result<Void, Error>?
    private var cancelTask: (@Sendable () -> Void)?
    private var cancelled = false

    func bindCancellation(_ cancel: @escaping @Sendable () -> Void) {
        if cancelled { cancel() }
        else if end == nil { cancelTask = cancel }
    }

    func write(_ part: LanguageStreamPart) async throws {
        if let end { try end.get(); return }
        if let reader {
            self.reader = nil
            reader.resume(returning: part)
        } else {
            try await withCheckedThrowingContinuation { pending = (part, $0) }
        }
    }

    func read() async throws -> LanguageStreamPart? {
        if let end { try end.get(); return nil }
        guard reader == nil else { throw AITextStreamReadError.alreadyConsumed }
        if let (part, writer) = pending {
            pending = nil
            writer.resume()
            return part
        }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func cancel() {
        guard end == nil else { return }
        cancelled = true
        cancelTask?()
        finish(.failure(CancellationError()))
    }

    func finish(_ result: Result<Void, Error>) {
        guard end == nil else { return }
        end = result
        cancelTask = nil
        reader?.resume(with: result.map { nil })
        reader = nil
        pending?.1.resume(with: result)
        pending = nil
    }
}
