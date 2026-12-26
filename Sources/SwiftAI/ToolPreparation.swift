import Foundation
import CryptoKit
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities

struct AIPreparedTextStep {
    let model: any LanguageModel
    let request: LanguageModelRequest
    let executionTools: [AITool]
    let executionToolsByName: [String: AITool]
    let modelToolsByName: [String: AITool]
    let schemaOnlyToolNames: Set<String>
}

func prepareTextStep(
    _ context: AIPrepareStepContext,
    prepareStep: AIPrepareStep?,
    executableTools: [AITool],
    toolCallers: AIToolCallerRouting,
    discovery: AIToolDiscoveryState,
    baseAbortSignal: AIAbortSignal?,
    validatesSchemaOnlyTools: Bool,
    normalizeRequest: Bool = false
) async throws -> AIPreparedTextStep {
    let prepared = try await prepareStep?(context)
    let tools = try await discovery.prepare(tools: prepared?.executableTools ?? executableTools, routing: toolCallers, messages: (prepared?.request ?? context.request).messages)
    var modelTools = try toolsByName(from: tools.modelTools)
    let directExecutionTools = tools.executionTools.filter { modelTools[$0.name] != nil }
    let executionToolsByName = try toolsByName(from: directExecutionTools)
    var request = prepared?.request ?? context.request
    if normalizeRequest {
        request = try prepareLanguageModelCallOptions(request)
    }
    if request.abortSignal !== baseAbortSignal {
        request.abortSignal = mergeAbortSignals(request.abortSignal, baseAbortSignal)
    }
    request.toolCallConcurrency = request.toolCallConcurrency ?? context.initialRequest.toolCallConcurrency
    request.messages = appendToolCallerMessages(request.messages, additions: tools.callerMessages)
    if prepared?.executableTools != nil {
        request.tools = toolsDictionary(from: tools.modelTools)
    } else {
        request.tools.merge(toolsDictionary(from: tools.modelTools)) { _, typed in typed }
    }

    let schemaOnlyToolNames: Set<String> = validatesSchemaOnlyTools
        ? Set(request.tools.keys).subtracting(executionToolsByName.keys)
        : []
    if validatesSchemaOnlyTools {
        modelTools = modelValidationTools(request.tools, explicit: modelTools)
    }
    return AIPreparedTextStep(
        model: prepared?.model ?? context.model,
        request: request,
        executionTools: tools.executionTools,
        executionToolsByName: executionToolsByName,
        modelToolsByName: modelTools,
        schemaOnlyToolNames: schemaOnlyToolNames
    )
}


func prepareTools(
    tools: [String: JSONValue]?,
    toolOrder: [String]? = nil
) -> [JSONValue]? {
    guard let tools, !tools.isEmpty else { return nil }

    return orderedToolEntries(tools: tools, toolOrder: toolOrder).map { name, tool in
        let object = tool.objectValue
        if object?["type"]?.stringValue == "provider" || object?["id"]?.stringValue != nil {
            return .object([
                "type": .string("provider"),
                "name": .string(name),
                "id": object?["id"] ?? .string(name),
                "args": object?["args"] ?? .object([:])
            ])
        }

        var output: [String: JSONValue] = [
            "type": .string("function"),
            "name": .string(name),
            "inputSchema": aiFunctionToolInputSchema(tool)
        ]
        if let description = object?["description"] {
            output["description"] = description
        }
        if let inputExamples = object?["inputExamples"] {
            output["inputExamples"] = inputExamples
        }
        if let providerOptions = object?["providerOptions"] {
            output["providerOptions"] = providerOptions
        }
        if let strict = object?["strict"] {
            output["strict"] = strict
        }
        return .object(output)
    }
}

func filterActiveTools(
    tools: [String: JSONValue]?,
    activeTools: [String]?
) -> [String: JSONValue]? {
    guard let tools else { return nil }
    guard let activeTools else { return tools }

    return tools.filter { name, _ in activeTools.contains(name) }
}

func signToolApproval(
    secret: String,
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> String {
    signToolApproval(
        secret: Data(secret.utf8),
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
}

func signToolApproval(
    secret: Data,
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> String {
    let payload = toolApprovalSigningPayload(
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
    let signature = HMAC<SHA256>.authenticationCode(
        for: Data(payload.utf8),
        using: SymmetricKey(data: secret)
    )
    return canonicalBase64URL(Data(signature))
}

func verifyToolApprovalSignature(
    secret: String,
    signature: String,
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> Bool {
    verifyToolApprovalSignature(
        secret: Data(secret.utf8),
        signature: signature,
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
}

func verifyToolApprovalSignature(
    secret: Data,
    signature: String,
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> Bool {
    guard let signatureBytes = canonicalBase64URLData(signature) else { return false }
    let key = SymmetricKey(data: secret)
    let payload = toolApprovalSigningPayload(
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
    if HMAC<SHA256>.isValidAuthenticationCode(
        signatureBytes,
        authenticating: Data(payload.utf8),
        using: key
    ) {
        return true
    }

    guard !approvalID.contains("\n"),
          !toolCallID.contains("\n"),
          !toolName.contains("\n") else {
        return false
    }
    let legacyPayload = legacyToolApprovalSigningPayload(
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
    return HMAC<SHA256>.isValidAuthenticationCode(
        signatureBytes,
        authenticating: Data(legacyPayload.utf8),
        using: key
    )
}

func maybeSignApproval(
    secret: String?,
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> String? {
    guard let secret else { return nil }
    return signToolApproval(
        secret: secret,
        approvalID: approvalID,
        toolCallID: toolCallID,
        toolName: toolName,
        input: input
    )
}

func validateToolContext(
    toolName: String,
    context: JSONValue,
    contextSchema: JSONValue?
) throws -> JSONValue {
    guard let contextSchema else { return context }

    do {
        try AIJSONSchemaValidator.validate(context, schema: contextSchema)
        return context
    } catch let error as AITypeValidationError {
        throw AITypeValidationError(
            value: error.value,
            schema: error.schema,
            path: error.path,
            message: error.message,
            context: AITypeValidationContext(field: "tool context", entityName: toolName)
        )
    }
}

struct AICollectedToolApproval: Equatable, Sendable {
    var approvalRequest: AIToolApprovalRequest
    var approvalResponse: AIToolApprovalResponse
    var toolCall: AIToolCall
}

struct AICollectedToolApprovals: Equatable, Sendable {
    var approvedToolApprovals: [AICollectedToolApproval]
    var deniedToolApprovals: [AICollectedToolApproval]
    var invalidToolApprovals: [AIInvalidCollectedToolApproval] = []

    static var empty: AICollectedToolApprovals {
        AICollectedToolApprovals(approvedToolApprovals: [], deniedToolApprovals: [], invalidToolApprovals: [])
    }
}

struct AIInvalidCollectedToolApproval: Equatable, Sendable {
    var approval: AICollectedToolApproval
    var error: AIInvalidToolInputError
}

func collectToolApprovals(messages: [AIMessage]) throws -> AICollectedToolApprovals {
    guard let lastMessage = messages.last, lastMessage.role == .tool else {
        return .empty
    }

    var toolCallsByID: [String: AIToolCall] = [:]
    var toolCallOrder: [String: Int] = [:]
    var nextToolCallIndex = 0
    var approvalRequestsByID: [String: AIToolApprovalRequest] = [:]
    for message in messages where message.role == .assistant {
        for part in message.content {
            switch part {
            case let .toolCall(toolCall):
                toolCallsByID[toolCall.id] = toolCall
                toolCallOrder[toolCall.id] = nextToolCallIndex
                nextToolCallIndex += 1
            case let .toolApprovalRequest(request):
                approvalRequestsByID[request.id] = request
            case .text, .reasoning, .reasoningFile, .custom, .imageURL, .data, .file, .providerReference, .toolResult, .toolApprovalResponse:
                break
            }
        }
    }

    var toolResultsByToolCallID: [String: AIToolResult] = [:]
    for part in lastMessage.content {
        if case let .toolResult(result) = part {
            toolResultsByToolCallID[result.toolCallID] = result
        }
    }

    var approvedToolApprovals: [AICollectedToolApproval] = []
    var deniedToolApprovals: [AICollectedToolApproval] = []
    var collectedToolCallIDs = Set<String>()
    for part in lastMessage.content {
        guard case let .toolApprovalResponse(response) = part else { continue }
        guard let request = approvalRequestsByID[response.id] else {
            throw AIInvalidToolApprovalError(approvalID: response.id)
        }
        guard let toolCallID = request.toolCallID,
              let toolCall = toolCallsByID[toolCallID] else {
            throw AIToolCallNotFoundForApprovalError(
                toolCallID: request.toolCallID ?? "",
                approvalID: request.id
            )
        }
        if toolResultsByToolCallID[toolCallID] != nil {
            continue
        }
        guard collectedToolCallIDs.insert(toolCallID).inserted else { continue }

        let approval = AICollectedToolApproval(
            approvalRequest: request,
            approvalResponse: response,
            toolCall: toolCall
        )
        if response.approved {
            approvedToolApprovals.append(approval)
        } else {
            deniedToolApprovals.append(approval)
        }
    }

    approvedToolApprovals.sort { (toolCallOrder[$0.toolCall.id] ?? 0) < (toolCallOrder[$1.toolCall.id] ?? 0) }
    return AICollectedToolApprovals(
        approvedToolApprovals: approvedToolApprovals,
        deniedToolApprovals: deniedToolApprovals,
        invalidToolApprovals: []
    )
}

func validateApprovedToolApprovals(
    approvedToolApprovals: [AICollectedToolApproval],
    toolsByName: [String: AITool],
    request: LanguageModelRequest,
    toolApproval: AIToolApproval?,
    toolApprovalSecret: String? = nil
) async throws -> AICollectedToolApprovals {
    var approved: [AICollectedToolApproval] = []
    var denied: [AICollectedToolApproval] = []
    var invalid: [AIInvalidCollectedToolApproval] = []

    for collectedApproval in approvedToolApprovals {
        try request.abortSignal?.throwIfAborted()
        try Task.checkCancellation()
        var approval = collectedApproval
        let definition = toolsByName[approval.toolCall.name]
        approval.toolCall.toolMetadata = definition?.metadata
        approval.toolCall.title = definition?.title
        approval.toolCall.dynamic = definition?.dynamic ?? false
        let toolCall = approval.toolCall
        guard let tool = toolsByName[toolCall.name] else {
            throw AINoSuchToolError(toolName: toolCall.name, availableToolNames: Array(toolsByName.keys))
        }
        let arguments: JSONValue
        do {
            arguments = try toolArguments(from: toolCall)
        } catch let error as AIInvalidToolInputError {
            invalid.append(AIInvalidCollectedToolApproval(approval: approval, error: error))
            continue
        }

        if let toolApprovalSecret {
            let signature = approval.approvalRequest.providerMetadata["signature"]?.stringValue
            guard let signature else {
                throw AIInvalidToolApprovalSignatureError(
                    approvalID: approval.approvalRequest.id,
                    toolCallID: toolCall.id,
                    reason: "missing signature"
                )
            }

            let valid = verifyToolApprovalSignature(
                secret: toolApprovalSecret,
                signature: signature,
                approvalID: approval.approvalRequest.id,
                toolCallID: toolCall.id,
                toolName: toolCall.name,
                input: arguments
            )
            guard valid else {
                throw AIInvalidToolApprovalSignatureError(
                    approvalID: approval.approvalRequest.id,
                    toolCallID: toolCall.id,
                    reason: "invalid signature"
                )
            }
        }

        let inputSchemaInput = approval.approvalRequest.inputSchemaInput ?? arguments
        do {
            try validateToolArguments(inputSchemaInput, schema: tool.parameters, call: toolCall)
        } catch let error as AIInvalidToolInputError {
            invalid.append(AIInvalidCollectedToolApproval(approval: approval, error: error))
            continue
        }

        let revalidatedArguments: JSONValue
        do {
            revalidatedArguments = try await tool.refineArguments?(inputSchemaInput) ?? inputSchemaInput
        } catch {
            invalid.append(AIInvalidCollectedToolApproval(
                approval: approval,
                error: AIInvalidToolInputError(
                    toolName: toolCall.name,
                    toolCallID: toolCall.id,
                    input: inputSchemaInput,
                    message: "Approved tool input could not be refined: \(error)"
                )
            ))
            continue
        }
        try request.abortSignal?.throwIfAborted()
        try Task.checkCancellation()
        guard revalidatedArguments == arguments else {
            invalid.append(AIInvalidCollectedToolApproval(
                approval: approval,
                error: AIInvalidToolInputError(
                    toolName: toolCall.name,
                    toolCallID: toolCall.id,
                    input: inputSchemaInput,
                    message: "Approved tool input does not match the validated schema output."
                )
            ))
            continue
        }

        let approvalStatus = try await resolveToolApproval(
            toolsByName: toolsByName,
            toolCall: toolCall,
            arguments: arguments,
            request: request,
            toolApproval: toolApproval
        )

        try request.abortSignal?.throwIfAborted()
        try Task.checkCancellation()
        if case let .denied(reason) = approvalStatus {
            var deniedApproval = approval
            deniedApproval.approvalResponse.approved = false
            deniedApproval.approvalResponse.reason = reason ?? deniedApproval.approvalResponse.reason
            denied.append(deniedApproval)
        } else {
            approved.append(approval)
        }
    }

    return AICollectedToolApprovals(
        approvedToolApprovals: approved,
        deniedToolApprovals: denied,
        invalidToolApprovals: invalid
    )
}

private func toolApprovalSigningPayload(
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> String {
    let inputDigest = canonicalBase64URL(Data(SHA256.hash(data: Data(canonicalJSON(input).utf8))))
    let fields = [
        "ai-sdk-tool-approval-v1",
        approvalID,
        toolCallID,
        toolName,
        inputDigest
    ]
    .map(canonicalJSONStringLiteral)
    .joined(separator: ",")
    return "[\(fields)]"
}

private func legacyToolApprovalSigningPayload(
    approvalID: String,
    toolCallID: String,
    toolName: String,
    input: JSONValue
) -> String {
    let inputDigest = canonicalBase64URL(Data(SHA256.hash(data: Data(canonicalJSON(input).utf8))))
    return "\(approvalID)\n\(toolCallID)\n\(toolName)\n\(inputDigest)"
}

private func orderedToolEntries(
    tools: [String: JSONValue],
    toolOrder: [String]?
) -> [(String, JSONValue)] {
    guard let toolOrder else {
        return tools.map { ($0.key, $0.value) }
    }

    let ordered = tools
        .filter { name, _ in toolOrder.contains(name) }
        .sorted { lhs, rhs in
            (toolOrder.firstIndex(of: lhs.key) ?? Int.max) < (toolOrder.firstIndex(of: rhs.key) ?? Int.max)
        }
        .map { ($0.key, $0.value) }

    let unordered = tools
        .filter { name, _ in !toolOrder.contains(name) }
        .sorted { lhs, rhs in lhs.key < rhs.key }
        .map { ($0.key, $0.value) }

    return ordered + unordered
}
