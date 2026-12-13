import SwiftAIProvider

/// Returns a copy marked as a compaction summary, preserving content and options.
public func markSummaryMessage(_ message: AIMessage) -> AIMessage {
    var copy = message
    copy.summary = true
    return copy
}

public func createSummaryMessage(_ text: String) -> AIMessage {
    markSummaryMessage(.user(text))
}

public func createSummaryMessage(_ content: [AIContentPart]) -> AIMessage {
    AIMessage(role: .user, content: content, summary: true)
}

public func isSummaryMessage(_ message: AIMessage) -> Bool { message.summary }

public struct AISummaryExtraction: Equatable, Sendable {
    public let summary: AIMessage?
    /// Index of the most recent summary, or -1 when history contains none.
    public let summaryIndex: Int
    public let messages: [AIMessage]
}

public func extractSummary(_ messages: [AIMessage]) -> AISummaryExtraction {
    let index = messages.lastIndex(where: isSummaryMessage)
    return AISummaryExtraction(
        summary: index.map { messages[$0] },
        summaryIndex: index ?? -1,
        messages: messages.filter { !$0.summary }
    )
}

public struct AIMessageExchange: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case system, custom, user, assistant
        case toolExchange = "tool-exchange"
    }

    public let kind: Kind
    public let messages: [AIMessage]
    public let startIndex: Int
    public let endIndex: Int
}

public func isCustomMessage(_ message: AIMessage) -> Bool {
    message.role == .assistant && !message.content.isEmpty && message.content.allSatisfy {
        if case .custom = $0 { return true }
        return false
    }
}

private struct PendingExchange {
    var calls: Set<String> = []
    var approvals: Set<String> = []

    var isOpen: Bool { !calls.isEmpty || !approvals.isEmpty }

    @discardableResult
    mutating func apply(_ message: AIMessage, at index: Int, resultIndices: [String: Int]) -> Bool {
        var hasActivity = false
        for part in message.content {
            switch part {
            case .toolCall(let call):
                if !call.providerExecuted || resultIndices[call.id, default: -1] > index {
                    calls.insert(call.id)
                    hasActivity = true
                }
            case .toolApprovalRequest(let approval):
                approvals.insert(approval.id)
                hasActivity = true
            case .toolResult(let result):
                calls.remove(result.toolCallID)
            case .toolApprovalResponse(let approval):
                approvals.remove(approval.id)
            default:
                break
            }
        }
        return hasActivity
    }
}

/// Groups adjacent messages so slicing history preserves tool exchanges.
public func groupMessageExchanges(_ messages: [AIMessage]) -> [AIMessageExchange] {
    var resultIndices: [String: Int] = [:]
    for (index, message) in messages.enumerated() {
        for case .toolResult(let result) in message.content { resultIndices[result.toolCallID] = index }
    }

    var groups: [AIMessageExchange] = []
    var index = 0
    while index < messages.count {
        let start = index
        let message = messages[start]
        index += 1
        let kind: AIMessageExchange.Kind
        switch message.role {
        case .system:
            kind = .system
        case .user:
            kind = .user
        case .tool:
            kind = .toolExchange
            while index < messages.count, messages[index].role == .tool { index += 1 }
        case .assistant:
            if isCustomMessage(message) {
                kind = .custom
            } else {
                var pending = PendingExchange()
                let hasActivity = pending.apply(message, at: start, resultIndices: resultIndices)
                if hasActivity || (index < messages.count && messages[index].role == .tool) {
                    kind = .toolExchange
                    while index < messages.count {
                        let next = messages[index]
                        guard next.role == .tool || (next.role == .assistant && pending.isOpen) else { break }
                        pending.apply(next, at: index, resultIndices: resultIndices)
                        index += 1
                    }
                } else {
                    kind = .assistant
                }
            }
        }
        groups.append(AIMessageExchange(
            kind: kind, messages: Array(messages[start..<index]), startIndex: start, endIndex: index
        ))
    }
    return groups
}

public struct AIMessageHistorySplit: Equatable, Sendable {
    public let system: [AIMessage]
    public let custom: [AIMessage]
    public let older: [AIMessage]
    public let recent: [AIMessage]
}

public func splitMessages(
    _ messages: [AIMessage],
    keepRecentExchanges: Int,
    keepCurrentTurn: Bool = true
) -> AIMessageHistorySplit {
    splitMessageHistory(messages, keepCurrentTurn: keepCurrentTurn, maximum: max(0, keepRecentExchanges)) { _ in true }
}

public func splitMessages(
    _ messages: [AIMessage],
    maxRecentTokens: Int,
    keepRecentExchanges: Int? = nil,
    keepCurrentTurn: Bool = true,
    countTokens: (ArraySlice<AIMessage>) -> Int
) -> AIMessageHistorySplit {
    let limit = max(0, maxRecentTokens)
    return splitMessageHistory(messages, keepCurrentTurn: keepCurrentTurn, maximum: max(0, keepRecentExchanges ?? messages.count)) {
        countTokens($0) <= limit
    }
}

private func splitMessageHistory(
    _ messages: [AIMessage],
    keepCurrentTurn: Bool,
    maximum: Int,
    fits: (ArraySlice<AIMessage>) -> Bool
) -> AIMessageHistorySplit {
    let groups = groupMessageExchanges(messages)
    let remainingAfterSystem = groups.drop(while: { $0.kind == .system })
    let conversation = remainingAfterSystem.drop(while: { $0.kind == .custom })
    let systemEnd = remainingAfterSystem.first?.startIndex ?? messages.count
    let customEnd = conversation.first?.startIndex ?? messages.count
    var recentStart = messages.count
    for group in conversation.reversed().prefix(maximum) {
        guard fits(messages[group.startIndex...]) else { break }
        recentStart = group.startIndex
    }
    if keepCurrentTurn, let currentTurn = conversation.last(where: {
        $0.kind == .user && $0.messages.first?.summary == false
    }) {
        recentStart = min(recentStart, currentTurn.startIndex)
    }
    return AIMessageHistorySplit(
        system: Array(messages[..<systemEnd]),
        custom: Array(messages[systemEnd..<customEnd]),
        older: Array(messages[customEnd..<recentStart]),
        recent: Array(messages[recentStart...])
    )
}

public struct AIMapToolResultContext: Sendable {
    public let toolName: String
    public let toolCallID: String
    public let output: JSONValue
    public let role: MessageRole
    public let messageIndex: Int
    public let partIndex: Int
    /// Distance from the most recent exchange containing a tool result.
    public let exchangesFromEnd: Int
}

/// Transforms model-visible output while preserving the surrounding exchange.
public func mapToolResults(
    _ messages: [AIMessage],
    transform: (AIMapToolResultContext) throws -> JSONValue?
) rethrows -> [AIMessage] {
    var resultGroups: [AIMessageExchange] = []
    for group in groupMessageExchanges(messages) {
        let hasResults = group.messages.contains { message in
            (message.role == .tool || message.role == .assistant) &&
            message.content.contains { if case .toolResult = $0 { true } else { false } }
        }
        if hasResults { resultGroups.append(group) }
    }
    var updated = messages
    for (ordinal, group) in resultGroups.enumerated() {
        let distance = resultGroups.count - ordinal - 1
        for index in group.startIndex..<group.endIndex {
            let message = messages[index]
            guard message.role == .tool || message.role == .assistant else { continue }
            for (partIndex, part) in message.content.enumerated() {
                guard case .toolResult(var result) = part else { continue }
                let output = result.modelOutput ?? result.result
                if let replacement = try transform(.init(
                    toolName: result.toolName,
                    toolCallID: result.toolCallID,
                    output: output,
                    role: message.role,
                    messageIndex: index,
                    partIndex: partIndex,
                    exchangesFromEnd: distance
                )), replacement != output {
                    result.modelOutput = replacement
                    updated[index].content[partIndex] = .toolResult(result)
                }
            }
        }
    }
    return updated
}
