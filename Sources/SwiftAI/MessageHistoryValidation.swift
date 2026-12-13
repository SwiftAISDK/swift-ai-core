import SwiftAIProvider
import SwiftAIProviderUtilities

public struct AIMessageValidationIssue: Equatable, Sendable {
    public enum Code: String, Equatable, Sendable {
        case invalidSchema = "invalid-schema"
        case emptyHistory = "empty-history"
        case emptyMessage = "empty-message"
        case systemMessageDisallowed = "system-message-disallowed"
        case duplicateToolCall = "duplicate-tool-call"
        case orphanedToolResult = "orphaned-tool-result"
        case duplicateToolResult = "duplicate-tool-result"
        case missingToolResult = "missing-tool-result"
        case toolNameMismatch = "tool-name-mismatch"
        case orphanedApprovalRequest = "orphaned-approval-request"
        case orphanedApprovalResponse = "orphaned-approval-response"
        case duplicateApprovalResponse = "duplicate-approval-response"
        case pendingToolCallChanged = "pending-tool-call-changed"
    }

    public let code: Code
    public let message: String
    public let messageIndex: Int?
    public let partIndex: Int?
    public let toolCallID: String?
    public let approvalID: String?
}

public struct AIMessageHistoryValidation: Equatable, Sendable {
    /// The validated history when it has no issues.
    public let messages: [AIMessage]?
    public let issues: [AIMessageValidationIssue]
    public var valid: Bool { issues.isEmpty }
}

private struct HistoryCall {
    var index: Int
    var partIndex: Int
    var call: AIToolCall
}

private func orderedCalls(_ calls: [String: HistoryCall]) -> [HistoryCall] {
    calls.values.sorted { ($0.index, $0.partIndex) < ($1.index, $1.partIndex) }
}

private struct MessageHistoryValidator {
    var calls: [String: AIToolCall] = [:]
    var pending: [String: HistoryCall] = [:]
    var results: Set<String> = []
    var approvals: Set<String> = []
    var responses: Set<String> = []
    var issues: [AIMessageValidationIssue] = []
    var index = 0
    var partIndex: Int?

    mutating func issue(
        _ code: AIMessageValidationIssue.Code,
        _ message: String,
        call: String? = nil,
        approval: String? = nil,
        location: Int? = nil,
        withoutLocation: Bool = false
    ) {
        issues.append(.init(
            code: code, message: message, messageIndex: withoutLocation ? nil : location ?? index,
            partIndex: partIndex, toolCallID: call, approvalID: approval
        ))
    }

    mutating func check(_ message: AIMessage, allowSystem: Bool) {
        partIndex = nil
        if message.role == .system {
            if !allowSystem {
                issue(.systemMessageDisallowed, "System message at index \(index) is not allowed.")
            }
            if !message.content.allSatisfy({ $0.text != nil }) {
                issue(.invalidSchema, "System message at index \(index) must have text content.")
            }
        }

        if message.role == .system || message.role == .user {
            let role = message.role.rawValue
            for info in orderedCalls(pending) {
                let id = info.call.id
                issue(.missingToolResult, "Tool call \"\(id)\" has no tool result before \(role) message at index \(index).", call: id)
            }
            pending.removeAll()
        }
        if message.role == .system { return }
        guard !message.content.isEmpty || (message.role == .assistant && message.reasoning != nil) else {
            issue(.emptyMessage, "\(message.role.rawValue.capitalized) message at index \(index) has empty content.")
            return
        }
        for (offset, part) in message.content.enumerated() {
            partIndex = offset
            guard let problem = historyPartIssue(part, role: message.role) else {
                checkPart(part, role: message.role)
                continue
            }
            issue(.invalidSchema, problem)
        }
        partIndex = nil
    }

    mutating func checkPart(_ part: AIContentPart, role: MessageRole) {
        switch part {
        case .toolCall(let call):
            guard pending[call.id] == nil else {
                issue(.duplicateToolCall, "Duplicate unresolved tool call \"\(call.id)\" at message index \(index).", call: call.id)
                return
            }
            results.remove(call.id)
            calls[call.id] = call
            if !call.providerExecuted {
                pending[call.id] = HistoryCall(index: index, partIndex: partIndex ?? 0, call: call)
            }
        case .toolResult(let result):
            checkToolResult(result, role: role)
        case .toolApprovalRequest(let request):
            guard let id = request.toolCallID, calls[id] != nil else {
                issue(.orphanedApprovalRequest, "Tool approval request \"\(request.id)\" references unknown tool call \"\(request.toolCallID ?? "")\".",
                      call: request.toolCallID, approval: request.id)
                return
            }
            approvals.insert(request.id)
        case .toolApprovalResponse(let response):
            guard approvals.contains(response.id) || response.providerExecuted else {
                issue(.orphanedApprovalResponse, "Tool approval response \"\(response.id)\" at message index \(index) has no matching approval request.",
                      approval: response.id)
                return
            }
            if !responses.insert(response.id).inserted {
                issue(.duplicateApprovalResponse, "Duplicate tool approval response for \"\(response.id)\" at message index \(index).", approval: response.id)
            }
        default:
            break
        }
    }

    private mutating func checkToolResult(_ result: AIToolResult, role: MessageRole) {
        let id = result.toolCallID
        guard let call = calls[id] else {
            issue(.orphanedToolResult, "Tool result \"\(id)\" at message index \(index) has no matching preceding tool call.", call: id)
            return
        }
        if call.name != result.toolName {
            issue(.toolNameMismatch, "Tool result \"\(id)\" has toolName \"\(result.toolName)\" but call had \"\(call.name)\".", call: id)
        }
        if role == .assistant && !call.providerExecuted {
            issue(.orphanedToolResult, "Client-executed tool call \"\(id)\" must receive a result in a tool message.", call: id)
            return
        }
        if !results.insert(id).inserted {
            issue(.duplicateToolResult, "Duplicate tool result for \"\(id)\" at message index \(index).", call: id)
        }
        pending[id] = nil
    }

    mutating func checkPending(allowTrailing: Bool, previous: [AIMessage]?) {
        partIndex = nil
        if !allowTrailing {
            for info in orderedCalls(pending) {
                issue(.missingToolResult,
                      "Trailing tool call \"\(info.call.id)\" at message index \(info.index) has no matching tool result.",
                      call: info.call.id, location: info.index)
            }
        }

        guard let previous else { return }
        var previousPending: [String: HistoryCall] = [:]
        for (messageIndex, message) in previous.enumerated() {
            for (partIndex, part) in message.content.enumerated() {
                switch part {
                case .toolCall(let call) where !call.providerExecuted:
                    previousPending[call.id] = HistoryCall(index: messageIndex, partIndex: partIndex, call: call)
                case .toolResult(let result):
                    previousPending[result.toolCallID] = nil
                default:
                    break
                }
            }
        }
        for info in orderedCalls(previousPending) {
            let call = info.call
            guard let current = pending[call.id] else {
                issue(.pendingToolCallChanged, "Pending tool call \"\(call.id)\" from previous history must remain pending after rewriting.",
                      call: call.id, withoutLocation: true)
                continue
            }
            if current.call.name != call.name || !sameToolInput(current.call.arguments, call.arguments) {
                issue(.pendingToolCallChanged, "Pending tool call \"\(call.id)\" from previous history was modified during rewriting.",
                      call: call.id, location: current.index)
            }
        }
        for current in orderedCalls(pending) where previousPending[current.call.id] == nil {
            issue(.pendingToolCallChanged, "Tool call \"\(current.call.id)\" became pending after rewriting history.",
                  call: current.call.id, location: current.index)
        }
    }
}

private func sameToolInput(_ lhs: String, _ rhs: String) -> Bool {
    if lhs == rhs { return true }
    let left = safeParseJSON(lhs)
    let right = safeParseJSON(rhs)
    return left.success && right.success && left.value == right.value
}

private func historyPartIssue(_ part: AIContentPart, role: MessageRole) -> String? {
    let type: String
    let allowed: Bool
    switch part {
    case .text:
        type = "text"
        allowed = role == .user || role == .assistant
    case .imageURL:
        type = "image"
        allowed = role == .user
    case .data, .file, .providerReference:
        type = "file"
        allowed = role == .user || role == .assistant
    case .custom(let value, _):
        type = "custom"
        allowed = role == .assistant
        if allowed, value["kind"]?.stringValue?.isEmpty != false {
            return "\"custom\" part must have a non-empty string \"kind\" field."
        }
    case .reasoning:
        type = "reasoning"
        allowed = role == .assistant
    case .reasoningFile:
        type = "reasoning-file"
        allowed = role == .assistant
    case .toolCall(let call):
        type = "tool-call"
        allowed = role == .assistant
        if allowed, call.id.isEmpty || call.name.isEmpty {
            return "\"tool-call\" part must have non-empty string \"toolCallId\" and \"toolName\"."
        }
    case .toolResult(let result):
        type = "tool-result"
        allowed = role == .tool || role == .assistant
        if allowed, result.toolCallID.isEmpty || result.toolName.isEmpty {
            return "\"tool-result\" part must have non-empty \"toolCallId\" and \"toolName\"."
        }
    case .toolApprovalRequest(let request):
        type = "tool-approval-request"
        allowed = role == .assistant
        if allowed, request.id.isEmpty || request.toolCallID?.isEmpty != false {
            return "\"tool-approval-request\" part must have non-empty \"approvalId\" and \"toolCallId\"."
        }
    case .toolApprovalResponse(let response):
        type = "tool-approval-response"
        allowed = role == .tool
        if allowed, response.id.isEmpty {
            return "\"tool-approval-response\" part must have a non-empty \"approvalId\"."
        }
    }
    return allowed ? nil : "Part type \"\(type)\" is not valid in a \"\(role.rawValue)\" message."
}

/// Validates role and part shape, tool pairing, approvals and pending calls.
/// Use previousMessages to check that a rewritten history preserves open calls.
public func validateModelMessages(
    _ messages: [AIMessage],
    previousMessages: [AIMessage]? = nil,
    allowSystemMessages: Bool = true,
    allowTrailingPendingToolCalls: Bool = true
) -> AIMessageHistoryValidation {
    var validator = MessageHistoryValidator()
    if previousMessages?.isEmpty == false && messages.isEmpty {
        validator.issue(.emptyHistory, "Rewritten history cannot be empty when the previous history was non-empty.", withoutLocation: true)
    }
    for (index, message) in messages.enumerated() {
        validator.index = index
        validator.check(message, allowSystem: allowSystemMessages)
    }
    validator.checkPending(allowTrailing: allowTrailingPendingToolCalls, previous: previousMessages)
    return AIMessageHistoryValidation(messages: validator.issues.isEmpty ? messages : nil, issues: validator.issues)
}
