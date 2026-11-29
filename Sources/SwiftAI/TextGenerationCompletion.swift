import SwiftAIProvider
import SwiftAIProviderUtilities

/// The facade-level finish of a text stream, after any tool-loop work completes.
public struct AIStreamTextEndEvent: Equatable, Sendable {
    public let finishReason: String?
    public let stoppedBy: AITextStoppedBy
    public let usage: TokenUsage?
}

/// Text parts and the independently awaitable completion of the same stream.
public struct AITextStreamingResult: Sendable {
    public let parts: AsyncThrowingStream<LanguageStreamPart, Error>
    private let completionTask: Task<AIStreamTextEndEvent, Error>

    init(parts: AsyncThrowingStream<LanguageStreamPart, Error>, completionTask: Task<AIStreamTextEndEvent, Error>) {
        self.parts = parts
        self.completionTask = completionTask
    }

    public var completion: AIStreamTextEndEvent { get async throws { try await completionTask.value } }
    public var stoppedBy: AITextStoppedBy { get async throws { try await completionTask.value.stoppedBy } }
}

extension AI {
    /// Uses a call-scoped warning handler instead of the active logger.
    public static func generateText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        toolCallers: AIToolCallerRouting = [:],
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        retryPolicy: AIRetryPolicy = .default,
        telemetry: Telemetry.Options? = nil,
        includeResponseBody: Bool = false,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onWarning: AICallback<AIWarningLogEvent>?,
        onEnd: AICallback<TextGenerationResult>? = nil
    ) async throws -> TextGenerationResult {
        let generate = {
            try await generateText(
                model: model, request: request, executableTools: executableTools, maxSteps: maxSteps,
                toolCallers: toolCallers, stopWhen: stopWhen, prepareStep: prepareStep,
                toolApproval: toolApproval, toolApprovalSecret: toolApprovalSecret, repairToolCall: repairToolCall,
                retryPolicy: retryPolicy, telemetry: telemetry, includeResponseBody: includeResponseBody,
                experimentalSteering: experimentalSteering, onStepError: onStepError
            )
        }
        let result = if let onWarning {
            try await AIWarningLogging.withCallback(onWarning, operation: generate)
        } else {
            try await generate()
        }
        await notify(event: result, callback: onEnd)
        return result
    }

    /// Uses a call-scoped warning handler for the ordinary stream of model parts.
    public static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil,
        onWarning: @escaping AICallback<AIWarningLogEvent>
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        AIWarningLogging.withStreamCallback(onWarning) {
            streamText(
                model: model, request: request, executableTools: executableTools, maxSteps: maxSteps,
                stopWhen: stopWhen, prepareStep: prepareStep, toolCallers: toolCallers,
                toolApproval: toolApproval, toolApprovalSecret: toolApprovalSecret, repairToolCall: repairToolCall,
                timeoutNanoseconds: timeoutNanoseconds, timeout: timeout, retryPolicy: retryPolicy,
                streamRetries: streamRetries, telemetry: telemetry, experimentalSteering: experimentalSteering,
                onStepError: onStepError, onError: onError, onAbort: onAbort
            )
        }
    }

    /// Starts one text stream and exposes the facade-level completion separately from model parts.
    public static func streamTextResult(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil,
        onWarning: AICallback<AIWarningLogEvent>? = nil,
        onEnd: AICallback<AIStreamTextEndEvent>? = nil
    ) -> AITextStreamingResult {
        let state = AISteeringStepResults()
        let makeStream = {
            AISteeringContext.$streamResults.withValue(state) {
                streamText(
                    model: model, request: request, executableTools: executableTools, maxSteps: maxSteps,
                    stopWhen: stopWhen, prepareStep: prepareStep, toolCallers: toolCallers,
                    toolApproval: toolApproval, toolApprovalSecret: toolApprovalSecret, repairToolCall: repairToolCall,
                    timeoutNanoseconds: timeoutNanoseconds, timeout: timeout, retryPolicy: retryPolicy,
                    streamRetries: streamRetries, telemetry: telemetry, experimentalSteering: experimentalSteering,
                    onStepError: onStepError, onError: onError, onAbort: { event in
                        state.recordAbort(event.reason)
                        try? await onAbort?(event)
                    }
                )
            }
        }
        let stream = if let onWarning {
            AIWarningLogging.withStreamCallback(onWarning, operation: makeStream)
        } else {
            makeStream()
        }
        let (parts, continuation) = AsyncThrowingStream<LanguageStreamPart, Error>.makeStream()
        let task = Task {
            do {
                for try await part in stream {
                    try Task.checkCancellation()
                    continuation.yield(part)
                }
                try Task.checkCancellation()
                try request.abortSignal?.throwIfAborted()
                if let abort = state.abortError { throw abort }
                let steps = state.steps
                guard let finalStep = steps.last else {
                    throw AIError.invalidResponse(provider: model.providerID, message: "The stream ended without completing a model step.")
                }
                let stoppedBy = state.stoppedBy ?? textStoppedBy(
                    finishReason: finalStep.finishReason, calls: finalStep.toolCalls,
                    results: finalStep.toolResults, approvals: finalStep.toolApprovalRequests,
                    approvalResponses: finalStep.toolApprovalResponses
                )
                let usage: TokenUsage? = steps.reduce(nil) { sumTokenUsage($0, $1.usage) }
                let end = AIStreamTextEndEvent(finishReason: finalStep.finishReason, stoppedBy: stoppedBy, usage: usage)
                await notify(event: end, callback: onEnd)
                continuation.finish()
                return end
            } catch {
                continuation.finish(throwing: error)
                throw error
            }
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        return AITextStreamingResult(parts: parts, completionTask: task)
    }
}

func hasPendingTextApproval(_ approvals: [AIToolApprovalRequest], responses: [AIToolApprovalResponse]) -> Bool {
    let responseIDs = Set(responses.map(\.id))
    return approvals.contains { !$0.isAutomatic && !responseIDs.contains($0.id) }
}

func textStoppedBy(
    finishReason: String?,
    calls: [AIToolCall],
    results: [AIToolResult],
    approvals: [AIToolApprovalRequest],
    approvalResponses: [AIToolApprovalResponse] = []
) -> AITextStoppedBy {
    if finishReason == "interrupted" { return .model }
    let completed = Set(results.map(\.toolCallID))
    let waitingForTool = calls.contains { !$0.providerExecuted && !completed.contains($0.id) }
    if waitingForTool && !isAutomaticToolExecutionAllowed(finishReason: finishReason) { return .model }
    if hasPendingTextApproval(approvals, responses: approvalResponses) { return .approval }
    return waitingForTool ? .toolWithoutExecute : .model
}
