import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities


enum StreamTextTelemetryPart: Sendable {
    case part(LanguageStreamPart)
    case retryAttemptBoundary
}

func streamTextWithTelemetry(
    makeStream: @escaping @Sendable () async throws -> AsyncThrowingStream<LanguageStreamPart, Error>,
    operationID: String,
    providerID: String,
    modelID: String?,
    input: JSONValue?,
    retryPolicy: AIRetryPolicy,
    streamRetries: Int? = nil,
    telemetry: Telemetry.Options?,
    redactor: AITelemetryRedactor? = nil,
    abortSignal: AIAbortSignal? = nil,
    logWarnings: Bool = true,
    onStepError: (@Sendable (any Error) async -> Void)? = nil,
    onError: AIGenerationOnError? = nil,
    onAbort: (@Sendable ((any Error)?) async -> Void)? = nil,
    reportsStepErrors: Bool = true,
    wrapLanguageModelCall: Bool = true
) -> AsyncThrowingStream<LanguageStreamPart, Error> {
    publicLanguageStream(
        streamTextWithTelemetryParts(
            makeStream: makeStream,
            operationID: operationID,
            providerID: providerID,
            modelID: modelID,
            input: input,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            redactor: redactor,
            abortSignal: abortSignal,
            logWarnings: logWarnings,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort,
            reportsStepErrors: reportsStepErrors,
            wrapLanguageModelCall: wrapLanguageModelCall
        )
    )
}

func streamTextWithTelemetryParts(
    makeStream: @escaping @Sendable () async throws -> AsyncThrowingStream<LanguageStreamPart, Error>,
    operationID: String,
    providerID: String,
    modelID: String?,
    input: JSONValue?,
    retryPolicy: AIRetryPolicy,
    streamRetries: Int? = nil,
    telemetry: Telemetry.Options?,
    redactor: AITelemetryRedactor? = nil,
    abortSignal: AIAbortSignal? = nil,
    logWarnings: Bool = true,
    onStepError: (@Sendable (any Error) async -> Void)? = nil,
    onError: AIGenerationOnError? = nil,
    onAbort: (@Sendable ((any Error)?) async -> Void)? = nil,
    reportsStepErrors: Bool = true,
    wrapLanguageModelCall: Bool = true,
    steeringAttempt: AISteeringModelAttempt? = nil,
    modelCallTelemetry: Telemetry.Options? = nil,
    promptWarnings: [AIWarning] = [],
    singleStepResult: AISteeringStepResults? = nil
) -> AsyncThrowingStream<StreamTextTelemetryPart, Error> {
    let dispatcher = TelemetryDispatcher(options: telemetry, redactor: redactor)
    let modelCallDispatcher = TelemetryDispatcher(options: wrapLanguageModelCall ? modelCallTelemetry ?? telemetry : nil, redactor: redactor)
    let callID = UUID().uuidString
    let started = DispatchTime.now().uptimeNanoseconds
    let terminalState = AIStreamTerminalState()

    return AsyncThrowingStream { continuation in
        let task = Task {
            var step = LanguageStreamToolStep()
            var hasStartedStep = false

            do {
                await dispatcher.record(telemetryEvent(
                    kind: .start,
                    callID: callID,
                    operationID: operationID,
                    providerID: providerID,
                    modelID: modelID,
                    options: telemetry,
                    maxRetries: retryPolicy.maxRetries,
                    input: input
                ))
                try validateRetryPolicy(retryPolicy)
                if let streamRetries, streamRetries < 0 {
                    throw AIError.invalidArgument(
                        argument: "streamRetries",
                        message: "streamRetries must be greater than or equal to zero."
                    )
                }
                let automaticStreamRetries = streamRetries ?? 0
                let canRetryAfterStreamStart = automaticStreamRetries > 0
                if logWarnings, !promptWarnings.isEmpty {
                    await AIWarningLogging.logWarnings(promptWarnings, providerID: nil, modelID: nil)
                }

                var errors: [String] = []
                var retriesUsed = 0
                var requestRetryBudget = retryPolicy.maxRetries
                var delay = retryPolicy.initialDelayNanoseconds
                var streamBackoff = retryPolicy.initialDelayNanoseconds
                var streamRetryCount = 0
                var automaticRetryCount = 0
                var callbackRetried = false
                while true {
                    var yieldedPart = false
                    var receivedPart = false
                    var attemptStep = LanguageStreamToolStep()
                    var bufferedAttemptParts: [LanguageStreamPart] = []
                    var isBufferingAttemptParts = false
                    var openTextPartIDs: Set<String> = []
                    var openReasoningPartIDs: Set<String> = []
                    var providerExecutedToolCallIDs: Set<String> = []
                    var retryFailure: AIStreamProviderError?
                    var retryBeforeOutput = false
                    var hasAttemptOutput = false
                    var streamEndedWithoutOutput = false
                    var receivedSemanticOutput = false
                    var receivedTerminalPart = false
                    var sentPromptWarnings = promptWarnings.isEmpty
                    do {
                        try steeringAttempt?.checkForInterrupt()
                        hasStartedStep = true
                        let stream = try await modelCallDispatcher.executeLanguageModelCall(
                            callID: callID,
                            operationID: operationID,
                            providerID: providerID,
                            modelID: modelID,
                            operation: makeStream
                        )
                        for try await part in stream {
                            try Task.checkCancellation()
                            try steeringAttempt?.checkForInterrupt()
                            receivedPart = true
                            let outgoingPart: LanguageStreamPart
                            switch part {
                            case let .streamStart(providerWarnings) where !sentPromptWarnings:
                                sentPromptWarnings = true
                                outgoingPart = .streamStart(warnings: promptWarnings + providerWarnings)
                            case let .requestMetadata(metadata):
                                outgoingPart = .requestMetadata(sanitizedRequestMetadata(metadata))
                            case let .toolCall(call) where call.providerExecuted:
                                providerExecutedToolCallIDs.insert(call.id)
                                outgoingPart = part
                            case var .toolResult(result) where providerExecutedToolCallIDs.contains(result.toolCallID):
                                result.providerExecuted = true
                                outgoingPart = .toolResult(result)
                            case let .finish(reason, usage) where reason == nil && attemptStep.hasUnterminatedInBandError:
                                outgoingPart = .finish(reason: "error", usage: usage)
                            case let .finishMetadata(reason, usage, metadata) where reason == nil && attemptStep.hasUnterminatedInBandError:
                                outgoingPart = .finishMetadata(reason: "error", usage: usage, providerMetadata: metadata)
                            default:
                                outgoingPart = part
                            }
                            receivedSemanticOutput = receivedSemanticOutput || isStreamRetrySemanticOutput(outgoingPart)
                            receivedTerminalPart = receivedTerminalPart || outgoingPart.isStreamRetryTerminalPart

                            if let providerError = outgoingPart.streamProviderError {
                                // Provider overload after the headers may still be
                                // part of opening the model call. Once any output
                                // has been forwarded, only explicit stream retry
                                // policy may restart that attempt.
                                if !hasAttemptOutput, providerError.isRetryable, retriesUsed < retryPolicy.maxRetries {
                                    retryFailure = providerError
                                    retryBeforeOutput = true
                                    break
                                }
                                let retryRequest = AIGenerationRetryRequest()
                                try? await onError?(AIGenerationErrorEvent(error: providerError, retryRequest: retryRequest))
                                if providerError.isRetryable, automaticRetryCount < automaticStreamRetries {
                                    automaticRetryCount += 1
                                    retryFailure = providerError
                                    break
                                }
                                if retryRequest.isRequested, !callbackRetried {
                                    callbackRetried = true
                                    retryFailure = providerError
                                    break
                                }
                            }

                            if outgoingPart.countsAsAttemptOutput {
                                hasAttemptOutput = true
                            }

                            if let steeringAttempt, outgoingPart.closesSteeringInterruptWindow {
                                steeringAttempt.closeWindow()
                                try steeringAttempt.checkForInterrupt()
                            }

                            if outgoingPart.streamProviderError != nil,
                               !bufferedAttemptParts.isEmpty {
                                for bufferedPart in bufferedAttemptParts {
                                    updateStreamRetryOpenParts(
                                        bufferedPart,
                                        textIDs: &openTextPartIDs,
                                        reasoningIDs: &openReasoningPartIDs
                                    )
                                    continuation.yield(.part(bufferedPart))
                                    yieldedPart = true
                                }
                                bufferedAttemptParts = []
                                isBufferingAttemptParts = false
                            }

                            if !sentPromptWarnings && outgoingPart.startsPromptWarningStream {
                                sentPromptWarnings = true
                                let start = LanguageStreamPart.streamStart(warnings: promptWarnings)
                                attemptStep.record(start)
                                continuation.yield(.part(start))
                                yieldedPart = true
                            }
                            attemptStep.record(outgoingPart)
                            if canRetryAfterStreamStart, outgoingPart != .ping,
                               isBufferingAttemptParts || isStreamRetryBufferedPart(outgoingPart) {
                                isBufferingAttemptParts = true
                                bufferedAttemptParts.append(outgoingPart)
                                continue
                            }
                            updateStreamRetryOpenParts(
                                outgoingPart,
                                textIDs: &openTextPartIDs,
                                reasoningIDs: &openReasoningPartIDs
                            )
                            continuation.yield(.part(outgoingPart))
                            yieldedPart = true
                        }

                        if let retryFailure {
                            let headers = retryFailure.responseHeaders ?? attemptStep.responseMetadata.headers
                            let backoff: UInt64
                            let attempt: Int
                            let maxRetries: Int
                            if retryBeforeOutput {
                                backoff = delay
                                delay = nextDelay(current: delay, policy: retryPolicy)
                                retriesUsed += 1
                                requestRetryBudget = retryPolicy.maxRetries - retriesUsed
                                attempt = retriesUsed
                                maxRetries = retryPolicy.maxRetries
                            } else {
                                streamRetryCount += 1
                                backoff = streamBackoff
                                streamBackoff = nextDelay(current: streamBackoff, policy: retryPolicy)
                                retriesUsed = 0
                                requestRetryBudget = retryPolicy.maxRetries
                                delay = retryPolicy.initialDelayNanoseconds
                                attempt = streamRetryCount
                                maxRetries = automaticStreamRetries + (callbackRetried ? 1 : 0)
                            }
                            errors.removeAll()
                            let sleepDelay = retryHeaderDelayNanoseconds(from: headers, exponentialBackoffDelay: backoff) ?? backoff
                            for id in openTextPartIDs.sorted() {
                                continuation.yield(.part(.textEnd(id: id)))
                            }
                            for id in openReasoningPartIDs.sorted() {
                                continuation.yield(.part(.reasoningEnd(id: id)))
                            }
                            openTextPartIDs.removeAll()
                            openReasoningPartIDs.removeAll()
                            await dispatcher.record(telemetryEvent(
                                kind: .retry,
                                callID: callID,
                                operationID: operationID,
                                providerID: providerID,
                                modelID: modelID,
                                options: telemetry,
                                attempt: attempt,
                                maxRetries: maxRetries,
                                delayNanoseconds: sleepDelay,
                                durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                                errorDescription: String(describing: retryFailure)
                            ))
                            continuation.yield(.retryAttemptBoundary)
                            try await sleep(nanoseconds: sleepDelay, abortSignal: steeringAttempt?.signal ?? abortSignal)
                            try steeringAttempt?.checkForInterrupt()
                            continue
                        }

                        steeringAttempt?.closeWindow()
                        try steeringAttempt?.checkForInterrupt()

                        if !receivedTerminalPart && !receivedSemanticOutput {
                            streamEndedWithoutOutput = true
                            throw AIError.invalidResponse(
                                provider: providerID,
                                message: "No output generated. The model stream ended without a finish chunk."
                            )
                        }

                        for bufferedPart in bufferedAttemptParts {
                            updateStreamRetryOpenParts(
                                bufferedPart,
                                textIDs: &openTextPartIDs,
                                reasoningIDs: &openReasoningPartIDs
                            )
                            continuation.yield(.part(bufferedPart))
                            yieldedPart = true
                        }
                        step = attemptStep
                        if step.hasUnterminatedInBandError {
                            let terminal = LanguageStreamPart.finishMetadata(
                                reason: "error",
                                usage: step.usage,
                                providerMetadata: [:]
                            )
                            step.record(terminal)
                            continuation.yield(.part(terminal))
                            yieldedPart = true
                        }
                        singleStepResult?.append(step.toolStep(
                            index: 0, toolResults: [], approvalRequests: [], approvalResponses: []
                        ))
                        if await terminalState.claimTerminalEvent() {
                            if dispatcher.isEnabled {
                                var result = TextGenerationResult(
                                    text: step.text,
                                    reasoning: step.reasoning,
                                    finishReason: step.finishReason,
                                    usage: step.usage,
                                    toolCalls: step.toolCalls,
                                    toolApprovalRequests: step.approvalRequests,
                                    toolApprovalResponses: step.approvalResponses,
                                    providerMetadata: step.providerMetadata,
                                    rawValue: .object([:]),
                                    warnings: step.warnings,
                                    requestMetadata: step.requestMetadata ?? input.map { AIRequestMetadata(body: $0) } ?? AIRequestMetadata(),
                                    responseMetadata: step.responseMetadata
                                )
                                result.content = step.orderedContent
                                await dispatcher.record(telemetryEvent(
                                    kind: .end,
                                    callID: callID,
                                    operationID: operationID,
                                    providerID: providerID,
                                    modelID: modelID,
                                    options: telemetry,
                                    maxRetries: retryPolicy.maxRetries,
                                    durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                                    output: textGenerationTelemetryOutput(result),
                                    usage: result.usage,
                                    warnings: result.warnings,
                                    providerMetadata: result.providerMetadata,
                                    responseMetadata: result.responseMetadata,
                                    useResponseModelID: true,
                                    requestURL: result.requestMetadata.url
                                ))
                            }
                            if logWarnings {
                                let providerWarnings = Array(step.warnings.dropFirst(promptWarnings.count))
                                if promptWarnings.isEmpty || !providerWarnings.isEmpty {
                                    await AIWarningLogging.logWarnings(providerWarnings, providerID: providerID, modelID: modelID)
                                }
                            }
                        }
                        continuation.finish()
                        return
                    } catch {
                        if steeringAttempt?.isInterrupted == true, !isTextStreamTimeout(error) {
                            for id in openTextPartIDs.sorted() {
                                continuation.yield(.part(.textEnd(id: id)))
                            }
                            for id in openReasoningPartIDs.sorted() {
                                continuation.yield(.part(.reasoningEnd(id: id)))
                            }
                            throw AISteeringInterruptedAttempt()
                        }
                        if error is CancellationError {
                            throw AIRetryError(reason: .cancelled, attempts: errors.count + 1, errors: errors)
                        }
                        if streamEndedWithoutOutput {
                            throw error
                        }
                        // Timeout and caller cancellation always take priority.
                        if error is AIAbortError || isTextStreamTimeout(error) { throw error }
                        try (steeringAttempt?.signal ?? abortSignal)?.throwIfAborted()
                        let inStream = yieldedPart || receivedPart
                        let retryable = isRetryable(error) || (error as? AIStreamProviderError)?.isRetryable == true
                        if inStream {
                            guard !hasAttemptOutput, retryable, retriesUsed < retryPolicy.maxRetries else { throw error }
                            errors.removeAll()
                        } else {
                            errors.append(String(describing: error))
                            let attempts = errors.count
                            guard requestRetryBudget > 0 else { throw error }
                            guard retriesUsed < retryPolicy.maxRetries else {
                                throw AIRetryError(reason: .maxRetriesExceeded, attempts: attempts, errors: errors)
                            }
                            guard retryable else {
                                if attempts == 1 { throw error }
                                throw AIRetryError(reason: .errorNotRetryable, attempts: attempts, errors: errors)
                            }
                        }
                        retriesUsed += 1
                        let headers = (error as? AIStreamProviderError)?.responseHeaders
                            ?? httpHeaders(from: error) ?? attemptStep.responseMetadata.headers
                        let sleepDelay = retryHeaderDelayNanoseconds(from: headers, exponentialBackoffDelay: delay) ?? delay
                        if inStream {
                            requestRetryBudget = retryPolicy.maxRetries - retriesUsed
                            continuation.yield(.retryAttemptBoundary)
                        }
                        await dispatcher.record(telemetryEvent(
                            kind: .retry,
                            callID: callID,
                            operationID: operationID,
                            providerID: providerID,
                            modelID: modelID,
                            options: telemetry,
                            attempt: retriesUsed,
                            maxRetries: retryPolicy.maxRetries,
                            delayNanoseconds: sleepDelay,
                            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                            errorDescription: String(describing: error)
                        ))
                        if sleepDelay > 0 {
                            try await sleep(nanoseconds: sleepDelay, abortSignal: steeringAttempt?.signal ?? abortSignal)
                        }
                        try steeringAttempt?.checkForInterrupt()
                        delay = nextDelay(current: delay, policy: retryPolicy)
                    }
                }
            } catch {
                steeringAttempt?.closeWindow()
                if steeringAttempt?.isInterrupted == true, !isTextStreamTimeout(error) {
                    continuation.finish(throwing: AISteeringInterruptedAttempt())
                    return
                }
                if isCausedByAbort(error) || abortSignal?.isAborted == true {
                    let abortDescription = abortSignal.flatMap { signal in
                        signal.isAborted ? signal.reason : nil
                    } ?? String(describing: error)
                    if await terminalState.claimTerminalEvent() {
                        await onAbort?(error)
                        await dispatcher.record(telemetryEvent(
                            kind: .abort,
                            callID: callID,
                            operationID: operationID,
                            providerID: providerID,
                            modelID: modelID,
                            options: telemetry,
                            maxRetries: retryPolicy.maxRetries,
                            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                            errorDescription: abortDescription
                        ))
                    }
                    if isTextStreamTimeout(error) { continuation.finish(throwing: error) }
                    else { continuation.finish() }
                } else {
                    if await terminalState.claimTerminalEvent() {
                        if hasStartedStep { await onStepError?(error) }
                        if operationID == "ai.streamText" && reportsStepErrors && hasStartedStep {
                            await dispatcher.record(telemetryEvent(kind: .stepError, callID: callID, operationID: operationID + ".step", providerID: providerID, modelID: modelID, options: telemetry, input: ["stepNumber": .number(Double(AITelemetryStepContext.stepNumber))], errorDescription: String(describing: error)))
                        }
                        try? await onError?(AIGenerationErrorEvent(error: error))
                        await dispatcher.record(telemetryEvent(
                            kind: .error,
                            callID: callID,
                            operationID: operationID,
                            providerID: providerID,
                            modelID: modelID,
                            options: telemetry,
                            maxRetries: retryPolicy.maxRetries,
                            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                            errorDescription: String(describing: error)
                        ))
                    }
                    continuation.finish(throwing: error)
                }
            }
        }

        continuation.onTermination = { termination in
            if case .cancelled = termination {
                let abortDescription = abortSignal.flatMap { signal in
                    signal.isAborted ? signal.reason : nil
                } ?? "Stream cancelled."
                Task {
                    if await terminalState.claimTerminalEvent() {
                        await onAbort?(CancellationError())
                        await dispatcher.record(telemetryEvent(
                            kind: .abort,
                            callID: callID,
                            operationID: operationID,
                            providerID: providerID,
                            modelID: modelID,
                            options: telemetry,
                            maxRetries: retryPolicy.maxRetries,
                            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
                            errorDescription: abortDescription
                        ))
                    }
                }
            }
            task.cancel()
        }
    }
}

func publicLanguageStream(
    _ stream: AsyncThrowingStream<StreamTextTelemetryPart, Error>
) -> AsyncThrowingStream<LanguageStreamPart, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                var hasContent = false
                for try await event in stream {
                    try Task.checkCancellation()
                    guard case let .part(part) = event else {
                        if hasContent { continuation.yield(.resetStep) }
                        hasContent = false
                        continue
                    }
                    if isStreamRetrySemanticOutput(part) { hasContent = true }
                    continuation.yield(part)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

func internalLanguageStream(
    _ stream: AsyncThrowingStream<LanguageStreamPart, Error>
) -> AsyncThrowingStream<StreamTextTelemetryPart, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                for try await part in stream {
                    try Task.checkCancellation()
                    continuation.yield(.part(part))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

private func isStreamRetryBufferedPart(_ part: LanguageStreamPart) -> Bool {
    switch part {
    case .toolInputStart, .toolInputStartText, .toolInputDelta, .toolInputEnd, .toolCallDelta,
         .toolCall, .toolResult, .toolApprovalRequest, .toolApprovalResponse:
        return true
    default:
        return false
    }
}

private func isStreamRetrySemanticOutput(_ part: LanguageStreamPart) -> Bool {
    switch part {
    case let .textDelta(delta), let .reasoningDelta(delta):
        return !delta.isEmpty
    case let .textDeltaPart(_, delta, _), let .reasoningDeltaPart(_, delta, _):
        return !delta.isEmpty
    case let .toolInputDelta(_, delta, _):
        return !delta.isEmpty
    case .file, .reasoningFile, .toolCall:
        return true
    default:
        return false
    }
}

extension LanguageStreamPart {
    var countsAsAttemptOutput: Bool {
        switch self {
        case .streamStart, .requestMetadata, .responseMetadata, .metadata, .ping, .raw, .error:
            return false
        default:
            return true
        }
    }

}

private extension LanguageStreamPart {
    var startsPromptWarningStream: Bool {
        switch self {
        case .ping, .raw, .requestMetadata, .responseMetadata, .metadata: return false
        default: return true
        }
    }

    var closesSteeringInterruptWindow: Bool {
        switch self {
        case .toolInputStart, .toolInputStartText, .toolCallDelta:
            return true
        default:
            return isStreamRetryTerminalPart || isStreamRetrySemanticOutput(self)
        }
    }

    var isStreamRetryTerminalPart: Bool {
        switch self {
        case .finish, .finishMetadata, .error:
            return true
        default:
            return false
        }
    }
}


private func updateStreamRetryOpenParts(
    _ part: LanguageStreamPart,
    textIDs: inout Set<String>,
    reasoningIDs: inout Set<String>
) {
    switch part {
    case let .textStart(id, _):
        textIDs.insert(id)
    case let .textEnd(id, _), let .textEndWithCitations(id, _, _):
        textIDs.remove(id)
    case let .reasoningStart(id, _):
        reasoningIDs.insert(id)
    case let .reasoningEnd(id, _):
        reasoningIDs.remove(id)
    default:
        break
    }
}
