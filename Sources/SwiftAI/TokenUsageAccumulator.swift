import Foundation
import SwiftAIProvider

public struct AITokenUsageRecord: Codable, Equatable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let totalTokens: Int
    public let cachedInputTokens: Int?
    public let cacheWriteTokens: Int?
    public let reasoningTokens: Int?
    public let stepNumber: Int?
    public let label: String?
}

public struct AITokenUsageTotals: Equatable, Sendable {
    public fileprivate(set) var inputTokens = 0
    public fileprivate(set) var outputTokens = 0
    public fileprivate(set) var totalTokens = 0
    public fileprivate(set) var cachedInputTokens = 0
    public fileprivate(set) var cacheWriteTokens = 0
    public fileprivate(set) var reasoningTokens = 0
}

public struct AITokenUsageSnapshot: Codable, Equatable, Sendable {
    public let records: [AITokenUsageRecord]

    public init(records: [AITokenUsageRecord]) { self.records = records }
}

/// Accumulates provider-reported usage across requests and agent steps.
public final class AITokenUsageAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [AITokenUsageRecord]

    public init(snapshot: AITokenUsageSnapshot? = nil) {
        entries = snapshot?.records ?? []
    }

    @discardableResult
    public func record(_ usage: TokenUsage, stepNumber: Int? = nil, label: String? = nil) -> AITokenUsageRecord {
        let input = usage.inputTokens ?? 0
        let output = usage.outputTokens ?? 0
        let record = AITokenUsageRecord(
            inputTokens: input, outputTokens: output, totalTokens: usage.totalTokens ?? safeTokenSum(input, output),
            cachedInputTokens: usage.inputTokensCacheRead, cacheWriteTokens: usage.inputTokensCacheWrite,
            reasoningTokens: usage.outputReasoningTokens, stepNumber: stepNumber, label: label
        )
        lock.withLock { entries.append(record) }
        return record
    }

    public func onStepEnd(_ step: AIToolStep) {
        record(step.usage ?? TokenUsage(), stepNumber: step.index)
    }

    public var last: AITokenUsageRecord? { lock.withLock { entries.last } }
    public var records: [AITokenUsageRecord] { lock.withLock { entries } }

    public var totals: AITokenUsageTotals {
        records.reduce(into: AITokenUsageTotals()) { totals, entry in
            totals.inputTokens = safeTokenSum(totals.inputTokens, entry.inputTokens)
            totals.outputTokens = safeTokenSum(totals.outputTokens, entry.outputTokens)
            totals.totalTokens = safeTokenSum(totals.totalTokens, entry.totalTokens)
            totals.cachedInputTokens = safeTokenSum(totals.cachedInputTokens, entry.cachedInputTokens ?? 0)
            totals.cacheWriteTokens = safeTokenSum(totals.cacheWriteTokens, entry.cacheWriteTokens ?? 0)
            totals.reasoningTokens = safeTokenSum(totals.reasoningTokens, entry.reasoningTokens ?? 0)
        }
    }

    public func reset() { lock.withLock { entries.removeAll() } }
    public func snapshot() -> AITokenUsageSnapshot { AITokenUsageSnapshot(records: records) }
}

public func tokenUsage(snapshot: AITokenUsageSnapshot? = nil) -> AITokenUsageAccumulator {
    AITokenUsageAccumulator(snapshot: snapshot)
}

private func safeTokenSum(_ lhs: Int, _ rhs: Int) -> Int {
    let (value, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? (rhs >= 0 ? Int.max : Int.min) : value
}
