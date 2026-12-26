import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities


extension AI {
    static func streamTextParts(
        model: any LanguageModel,
        request: LanguageModelRequest,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        logWarnings: Bool,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil,
        stepNumber: Int = 0,
        reportsStepErrors: Bool = true,
        steeringAttempt: AISteeringModelAttempt? = nil,
        modelCallTelemetry: Telemetry.Options? = nil
    ) -> AsyncThrowingStream<StreamTextTelemetryPart, Error> {
        let preparedRequest: LanguageModelRequest
        do {
            preparedRequest = try prepareLanguageModelCallOptions(request)
        } catch {
            return streamTextWithTelemetryParts(
                makeStream: { failingPartStream(error) },
                operationID: "ai.streamText",
                providerID: model.providerID,
                modelID: model.modelID,
                input: languageRequestTelemetryInput(request),
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                redactor: model.telemetryRedactor,
                abortSignal: request.abortSignal,
                logWarnings: logWarnings,
                onStepError: nil,
                onError: onError,
                onAbort: { error in try? await onAbort?(AIStreamTextAbortEvent(steps: [], reason: request.abortSignal?.reason ?? error.map { String(describing: $0) })) },
                reportsStepErrors: false
            )
        }
        if let timeoutNanoseconds, timeoutNanoseconds <= 0 {
            return streamTextWithTelemetryParts(
                makeStream: {
                    failingPartStream(AIError.invalidArgument(
                        argument: "timeoutNanoseconds",
                        message: "timeoutNanoseconds must be greater than zero."
                    ))
                },
                operationID: "ai.streamText",
                providerID: model.providerID,
                modelID: model.modelID,
                input: languageRequestTelemetryInput(preparedRequest),
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                redactor: model.telemetryRedactor,
                abortSignal: preparedRequest.abortSignal,
                logWarnings: logWarnings,
                onStepError: nil,
                onError: onError,
                onAbort: { error in try? await onAbort?(AIStreamTextAbortEvent(steps: [], reason: request.abortSignal?.reason ?? error.map { String(describing: $0) })) },
                reportsStepErrors: false
            )
        }
        if let validationError = validateStreamTimeoutConfiguration(timeout) {
            return streamTextWithTelemetryParts(
                makeStream: { failingPartStream(validationError) },
                operationID: "ai.streamText",
                providerID: model.providerID,
                modelID: model.modelID,
                input: languageRequestTelemetryInput(preparedRequest),
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                redactor: model.telemetryRedactor,
                abortSignal: preparedRequest.abortSignal,
                logWarnings: logWarnings,
                onStepError: nil,
                onError: onError,
                onAbort: { error in try? await onAbort?(AIStreamTextAbortEvent(steps: [], reason: request.abortSignal?.reason ?? error.map { String(describing: $0) })) },
                reportsStepErrors: false
            )
        }
        let totalTimeoutNanoseconds = minimumTimeoutNanoseconds(
            timeout?.totalNanoseconds,
            timeoutNanoseconds
        )
        let stepTimeoutNanoseconds = timeout?.stepNanoseconds
        let totalTimeoutController = totalTimeoutNanoseconds.map { _ in AIAbortController() }
        let stepTimeoutController = stepTimeoutNanoseconds.map { _ in AIAbortController() }
        let semanticTimeoutController = timeout?.firstChunkNanoseconds != nil
            || timeout?.chunkNanoseconds != nil
            ? AIAbortController()
            : nil
        var requestWithTimeoutSignals = preparedRequest
        requestWithTimeoutSignals.abortSignal = mergeAbortSignals(
            steeringAttempt?.signal ?? preparedRequest.abortSignal,
            totalTimeoutController?.signal,
            stepTimeoutController?.signal,
            semanticTimeoutController?.signal
        )
        let operationRequest = requestWithTimeoutSignals

        let retriedStream = streamTextWithTelemetryParts(
            makeStream: {
                let attemptTimeoutController = retryPolicy.timeoutNanoseconds.map { _ in
                    AIAbortController()
                }
                var attemptRequest = operationRequest
                attemptRequest.abortSignal = mergeAbortSignals(
                    operationRequest.abortSignal,
                    attemptTimeoutController?.signal
                )
                let downloadedRequest = try await downloadUnsupportedPromptAssets(
                    in: attemptRequest,
                    supportedURLs: model.supportedURLs
                )
                if steeringAttempt != nil { try request.abortSignal?.throwIfAborted() }
                steeringAttempt?.watch()
                let stream = streamWithAbortSignal(
                    model.stream(downloadedRequest),
                    abortSignal: downloadedRequest.abortSignal
                )
                let canonicalStream = canonicalLanguageStream(
                    stream,
                    providerID: model.providerID,
                    coalesceToolFinishes: !downloadedRequest.tools.isEmpty
                )
                let resolvedFileStream = resolvingGeneratedFileStream(
                    canonicalStream,
                    abortSignal: downloadedRequest.abortSignal,
                    download: downloadedRequest.experimentalDownload
                )
                // With `none`, raw tool parts reach timing and validation only.
                // They must not resolve approvals or invoke input callbacks.
                let forwardedStream = prepareToolChoice(downloadedRequest.toolChoice)["type"]?.stringValue == "none"
                    ? resolvedFileStream
                    : forwardedLanguageStream(resolvedFileStream, request: downloadedRequest)
                let outputTimedStream = streamWithSemanticOutputTimeouts(
                    forwardedStream,
                    firstChunkNanoseconds: timeout?.firstChunkNanoseconds,
                    chunkNanoseconds: timeout?.chunkNanoseconds,
                    abortController: semanticTimeoutController
                )
                let toolChoiceValidatedStream = validatedEnforcedToolChoiceStream(
                    outputTimedStream,
                    toolChoice: downloadedRequest.toolChoice,
                    providerID: model.providerID,
                    modelID: model.modelID
                )
                return streamWithTimeout(
                    toolChoiceValidatedStream,
                    timeoutNanoseconds: retryPolicy.timeoutNanoseconds,
                    abortController: attemptTimeoutController,
                    timeoutLabel: "Retry attempt"
                )
            },
            operationID: "ai.streamText",
            providerID: model.providerID,
            modelID: model.modelID,
            input: languageRequestTelemetryInput(operationRequest),
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            redactor: model.telemetryRedactor,
            abortSignal: operationRequest.abortSignal,
            logWarnings: logWarnings,
                onStepError: { error in
                    try? await onStepError?(AIGenerateTextStepErrorEvent(stepNumber: stepNumber, providerID: model.providerID, modelID: model.modelID, request: request, error: error))
                },
                onError: onError,
                onAbort: { error in try? await onAbort?(AIStreamTextAbortEvent(steps: [], reason: request.abortSignal?.reason ?? error.map { String(describing: $0) })) },
                reportsStepErrors: reportsStepErrors,
                steeringAttempt: steeringAttempt,
            modelCallTelemetry: modelCallTelemetry,
            promptWarnings: languageModelPromptWarnings(preparedRequest.messages),
            singleStepResult: AISteeringContext.streamResults
        )
        let stepTimedStream = streamWithTimeout(
            retriedStream,
            timeoutNanoseconds: stepTimeoutNanoseconds,
            abortController: stepTimeoutController,
            timeoutLabel: "Step"
        )
        return streamWithTimeout(
            stepTimedStream,
            timeoutNanoseconds: totalTimeoutNanoseconds,
            abortController: totalTimeoutController,
            timeoutLabel: "Total"
        )
    }

    static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        logWarnings: Bool,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        validatedEnforcedToolChoiceStream(
            publicLanguageStream(
            streamTextParts(
                model: model,
                request: request,
                timeoutNanoseconds: timeoutNanoseconds,
                timeout: timeout,
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                logWarnings: logWarnings,
                onStepError: onStepError,
                onError: onError,
                onAbort: onAbort
            )
            ),
            toolChoice: request.toolChoice,
            providerID: model.providerID,
            modelID: model.modelID
        )
    }

    public static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        if let experimentalSteering {
            return streamText(model: model, request: request, executableTools: [], maxSteps: 1, timeoutNanoseconds: timeoutNanoseconds, timeout: timeout, retryPolicy: retryPolicy, streamRetries: streamRetries, telemetry: telemetry, experimentalSteering: experimentalSteering, onStepError: onStepError, onError: onError, onAbort: onAbort)
        }
        return streamText(
            model: model,
            request: request,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            logWarnings: true,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }

    public static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        streamText(
            model: model,
            request: request,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: toolCallers,
            toolApproval: toolApproval,
            toolApprovalSecret: nil,
            repairToolCall: repairToolCall,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }

    public static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String?,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        guard !executableTools.isEmpty || prepareStep != nil || experimentalSteering != nil else {
            return streamText(
                model: model,
                request: request,
                timeoutNanoseconds: timeoutNanoseconds,
                timeout: timeout,
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                onStepError: onStepError,
                onError: onError,
                onAbort: onAbort
            )
        }
        if let validationError = validateStreamTimeoutConfiguration(timeout) {
            return streamTextWithTelemetry(
                makeStream: { failingPartStream(validationError) },
                operationID: "ai.streamText",
                providerID: model.providerID,
                modelID: model.modelID,
                input: languageRequestTelemetryInput(request),
                retryPolicy: .none,
                telemetry: telemetry,
                redactor: model.telemetryRedactor,
                abortSignal: request.abortSignal,
                logWarnings: false
            )
        }

        let explicitTotalTimeoutNanoseconds = minimumTimeoutNanoseconds(
            timeout?.totalNanoseconds,
            timeoutNanoseconds
        )
        let totalTimeoutNanoseconds = explicitTotalTimeoutNanoseconds
            ?? retryPolicy.timeoutNanoseconds
        let totalTimeoutController = totalTimeoutNanoseconds.map { _ in AIAbortController() }
        var requestWithTimeoutSignals = request
        requestWithTimeoutSignals.abortSignal = mergeAbortSignals(
            request.abortSignal,
            totalTimeoutController?.signal
        )
        let operationRequest = requestWithTimeoutSignals

        let stepResults = AISteeringContext.streamResults ?? AISteeringStepResults()
        let stream = AsyncThrowingStream<LanguageStreamPart, Error> { continuation in
            let task = AISteeringContext.$streamResults.withValue(nil) { Task {
                var steeringEndReason: AISteeringNotDeliveredReason = .error
                var steeringStarted = false
                defer { if steeringStarted { experimentalSteering?.end(operationRequest.abortSignal?.isAborted == true || Task.isCancelled ? .aborted : steeringEndReason) } }
                do {
                    try experimentalSteering?.start()
                    steeringStarted = true
                    if let validationError = validateStreamTimeoutConfiguration(timeout) {
                        throw validationError
                    }
                    guard maxSteps > 0 else {
                        throw AIError.invalidArgument(argument: "maxSteps", message: "maxSteps must be greater than zero.")
                    }

                    let initialRequest = operationRequest
                    var currentRequest = initialRequest
                    var steps: [AIToolStep] = []
                    var responseMessages: [AIMessage] = []
                    var pendingProviderExecutedToolCallIDs: Set<String> = []
                    let partIDReserver = LanguageStreamPartIDReserver()
                    let toolTelemetry = AIToolLoopTelemetryContext(
                        operationID: "ai.streamText",
                        providerID: model.providerID,
                        modelID: model.modelID,
                        telemetry: telemetry,
                        redactor: model.telemetryRedactor
                    )

                    let toolDiscovery = AIToolDiscoveryState()
                    let asyncTools = AIAsyncToolExecution()
                    defer { asyncTools.cancel() }
                    for index in 0..<maxSteps {
                        let stepDeadline = AIStreamTimeoutDeadline(
                            durationNanoseconds: timeout?.stepNanoseconds,
                            label: "Step"
                        )
                        stepDeadline.start()
                        defer { stepDeadline.cancel() }
                        do {
                        var stepCurrentRequest = currentRequest
                        stepCurrentRequest.abortSignal = mergeAbortSignals(
                            currentRequest.abortSignal,
                            stepDeadline.signal
                        )
                        let historicalApprovalExecution = try await executeHistoricalToolApprovals(
                            request: stepCurrentRequest,
                            toolsByName: try toolsByName(from: executableTools),
                            toolApproval: toolApproval,
                            toolApprovalSecret: toolApprovalSecret,
                            telemetry: toolTelemetry,
                            stepIndex: index
                        )
                        try stepDeadline.throwIfTimedOut()
                        if !historicalApprovalExecution.responseMessages.isEmpty {
                            responseMessages.append(contentsOf: historicalApprovalExecution.responseMessages)
                            stepCurrentRequest.messages.append(contentsOf: historicalApprovalExecution.responseMessages)
                            for approvalResponse in historicalApprovalExecution.approvalResponses {
                                continuation.yield(.toolApprovalResponse(approvalResponse))
                            }
                            for toolResult in historicalApprovalExecution.toolResults {
                                continuation.yield(.toolResult(toolResult))
                            }
                        }

                        var steeringMessages: [AIMessage] = []
                        var deliveredSteeringMessages: [AISteeringDeliveredMessage] = []
                        var notifiedStepStart = false
                        let preparedStep: AIPreparedTextStep
                        let step: LanguageStreamToolStep
                        while true {
                            steeringMessages.append(contentsOf: experimentalSteering?.takeMessages() ?? [])
                            var stepInput = stepCurrentRequest
                            stepInput.messages.append(contentsOf: steeringMessages)
                            var stepContext = AIPrepareStepContext(
                                model: model,
                                stepNumber: index,
                                steps: steps,
                                request: stepInput,
                                initialRequest: initialRequest,
                                responseMessages: responseMessages
                            )
                            stepContext.experimentalSteeringMessages = steeringMessages
                            let prepared = try await prepareTextStep(
                                stepContext,
                                prepareStep: prepareStep,
                                executableTools: executableTools,
                                toolCallers: toolCallers,
                                discovery: toolDiscovery,
                                baseAbortSignal: stepCurrentRequest.abortSignal,
                                validatesSchemaOnlyTools: experimentalSteering != nil,
                                normalizeRequest: true
                            )
                            if !notifiedStepStart {
                                await toolTelemetry.recordStepStart(index: index, maxSteps: maxSteps, model: prepared.model, request: prepared.request, tools: prepared.executionTools)
                                notifiedStepStart = true
                            }
                            try stepDeadline.throwIfTimedOut()
                            if experimentalSteering != nil {
                                try Task.checkCancellation()
                                try prepared.request.abortSignal?.throwIfAborted()
                            }
                            let delivered = experimentalSteering?.resolveTakenMessages(stepNumber: index, sentMessages: prepared.request.messages) ?? []
                            deliveredSteeringMessages.append(contentsOf: delivered)
                            for message in delivered {
                                continuation.yield(.steeringMessage(id: message.id, message: message.message, stepNumber: index))
                            }

                            let attempt = experimentalSteering.map { AISteeringModelAttempt(steering: $0, baseSignal: prepared.request.abortSignal) }
                            let previousSteps = steps
                            do {
                                step = try await withTaskCancellationHandler {
                                    try await forwardLanguageStream(
                                        streamTextParts(
                                            model: prepared.model,
                                            request: prepared.request,
                                            timeout: timeout.map {
                                                AIStreamTimeoutConfiguration(
                                                    firstChunkNanoseconds: $0.firstChunkNanoseconds,
                                                    chunkNanoseconds: $0.chunkNanoseconds
                                                )
                                            },
                                            retryPolicy: retryPolicy,
                                            streamRetries: streamRetries,
                                            telemetry: nil,
                                            logWarnings: true,
                                            onStepError: { event in
                                                var event = event
                                                event.steps = previousSteps
                                                try? await onStepError?(event)
                                                await toolTelemetry.recordStepError(event)
                                            },
                                            stepNumber: index,
                                            reportsStepErrors: false,
                                            steeringAttempt: attempt,
                                            modelCallTelemetry: attempt == nil ? nil : telemetry
                                        ),
                                        to: continuation,
                                        toolsByName: prepared.modelToolsByName,
                                        executionToolsByName: prepared.executionToolsByName,
                                        request: prepared.request,
                                        repairToolCall: repairToolCall,
                                        partIDReserver: partIDReserver
                                    )
                                } onCancel: {
                                    attempt?.cancel()
                                }
                                preparedStep = prepared
                                break
                            } catch is AISteeringInterruptedAttempt {
                                try stepDeadline.throwIfTimedOut()
                                guard try attempt?.shouldRedo() == true else { throw AISteeringInterruptedAttempt() }
                            }
                        }
                        let stepModel = preparedStep.model
                        let stepRequest = preparedStep.request
                        let executionToolsByName = preparedStep.executionToolsByName
                        let schemaOnlyToolNames = preparedStep.schemaOnlyToolNames
                        try stepDeadline.throwIfTimedOut()
                        try stepRequest.abortSignal?.throwIfAborted()
                        try Task.checkCancellation()
                        try validateEnforcedToolChoice(
                            stepRequest.toolChoice,
                            step: step,
                            providerID: stepModel.providerID,
                            modelID: stepModel.modelID
                        )
                        let waitName = stepRequest.tools.first { $0.value["id"] == "anthropic.wait_20261101" }?.key
                        let candidates = step.toolCalls.filter { !$0.providerExecuted && (!schemaOnlyToolNames.contains($0.name) || $0.name == waitName) }
                        var executableCalls: [AIToolCall] = []
                        for call in candidates {
                            if let tool = executionToolsByName[call.name], let context = stepRequest.toolContexts[call.name] {
                                do {
                                    _ = try validateToolContext(toolName: call.name, context: context, contextSchema: tool.contextSchema)
                                } catch let error as AITypeValidationError {
                                    // Approval validation fails the stream before any approval callback.
                                    // An execution-only error can be reported while sibling tools continue.
                                    guard tool.needsApproval == nil, toolApproval == nil, let onError else { throw error }
                                    try await onError(AIGenerationErrorEvent(error: error, retryRequest: AIGenerationRetryRequest()))
                                    continue
                                }
                            }
                            executableCalls.append(call)
                        }
                        let hasPending = await asyncTools.hasPending
                        let unresolvedCalls = step.toolCalls.filter { !$0.providerExecuted && schemaOnlyToolNames.contains($0.name) && $0.name != waitName }
                        let providerExecutedToolCallIDs = Set(step.toolCalls.filter(\.providerExecuted).map(\.id))
                        pendingProviderExecutedToolCallIDs.formUnion(providerExecutedToolCallIDs)
                        let providerExecutedToolResultIDs = Set(step.streamedToolResults.compactMap { result -> String? in
                            if result.providerExecuted
                                || providerExecutedToolCallIDs.contains(result.toolCallID)
                                || pendingProviderExecutedToolCallIDs.contains(result.toolCallID) {
                                return result.toolCallID
                            }
                            return nil
                        })
                        pendingProviderExecutedToolCallIDs.subtract(providerExecutedToolResultIDs)

                        if !isAutomaticToolExecutionAllowed(finishReason: step.finishReason) {
                            var completedStep = step.toolStep(
                                index: index,
                                toolResults: [],
                                approvalRequests: [],
                                approvalResponses: []
                            )
                            completedStep.providerID = stepModel.providerID
                            completedStep.modelID = stepModel.modelID
                            if completedStep.responseMetadata.modelID == nil {
                                completedStep.responseMetadata.modelID = stepModel.modelID
                            }
                            completedStep.experimentalSteeringMessages = deliveredSteeringMessages.map(\.message)
                            steps.append(completedStep)
                            stepResults.append(completedStep)
                            await toolTelemetry.recordStepEnd(completedStep)
                            try stepDeadline.throwIfTimedOut()
                            let isTruncated = step.finishReason == "length" || step.finishReason == "content-filter"
                            let steeringWaiting = experimentalSteering?.hasPendingMessages == true || (!isTruncated && experimentalSteering?.promoteQueuedMessage() == true)
                            let canContinueWithSteering = steeringWaiting
                                && step.finishReason != "interrupted" && step.finishReason != "error"
                                && executableCalls.isEmpty && unresolvedCalls.isEmpty
                            let stopped = canContinueWithSteering ? try await isStopConditionMet(stopWhen, steps: steps) : false
                            if canContinueWithSteering, !stopped, index < maxSteps - 1 {
                                let stepResponseMessages = try await toResponseMessages(content: completedStep.content.compactMap(\.responseMessagePart), toolsByName: executionToolsByName)
                                responseMessages.append(contentsOf: stepResponseMessages)
                                currentRequest = stepRequest
                                currentRequest.abortSignal = operationRequest.abortSignal
                                currentRequest.messages.append(contentsOf: stepResponseMessages)
                                continue
                            }
                            steeringEndReason = steeringCompletionReason(
                                finishReason: step.finishReason,
                                waitingForToolResults: !executableCalls.isEmpty || !unresolvedCalls.isEmpty,
                                stopped: stopped,
                                reachedStepLimit: experimentalSteering?.hasPendingMessages == true
                            )
                            if stopped || (canContinueWithSteering && index == maxSteps - 1) {
                                stepResults.setStoppedBy(.stopCondition)
                            }
                            continuation.finish()
                            return
                        }

                        guard !executableCalls.isEmpty || hasPending else {
                            var completedStep = step.toolStep(
                                index: index,
                                toolResults: [],
                                approvalRequests: [],
                                approvalResponses: []
                            )
                            completedStep.providerID = stepModel.providerID
                            completedStep.modelID = stepModel.modelID
                            if completedStep.responseMetadata.modelID == nil {
                                completedStep.responseMetadata.modelID = stepModel.modelID
                            }
                            completedStep.experimentalSteeringMessages = deliveredSteeringMessages.map(\.message)
                            steps.append(completedStep)
                            stepResults.append(completedStep)
                            await toolTelemetry.recordStepEnd(completedStep)
                            try stepDeadline.throwIfTimedOut()
                            if hasPendingTextApproval(completedStep.toolApprovalRequests, responses: completedStep.toolApprovalResponses) {
                                steeringEndReason = .waitingForToolResults
                                continuation.finish()
                                return
                            }
                            let isTruncated = step.finishReason == "length" || step.finishReason == "content-filter"
                            if pendingProviderExecutedToolCallIDs.isEmpty && unresolvedCalls.isEmpty && experimentalSteering?.hasPendingMessages != true && !isTruncated { _ = experimentalSteering?.promoteQueuedMessage() }
                            let canContinue = unresolvedCalls.isEmpty
                                && (!pendingProviderExecutedToolCallIDs.isEmpty || experimentalSteering?.hasPendingMessages == true)
                            if canContinue, try await isStopConditionMet(stopWhen, steps: steps) {
                                steeringEndReason = .stopCondition
                                stepResults.setStoppedBy(.stopCondition)
                                try stepDeadline.throwIfTimedOut()
                                continuation.finish()
                                return
                            }
                            let stepResponseMessages = try await toResponseMessages(
                                content: completedStep.content.compactMap(\.responseMessagePart),
                                toolsByName: executionToolsByName
                            )
                            responseMessages.append(contentsOf: stepResponseMessages)
                            currentRequest = stepRequest
                            currentRequest.abortSignal = operationRequest.abortSignal
                            currentRequest.messages.append(contentsOf: stepResponseMessages)
                            if !unresolvedCalls.isEmpty {
                                steeringEndReason = .waitingForToolResults
                                continuation.finish()
                                return
                            }
                            let steeringPending = experimentalSteering?.hasPendingMessages == true
                            guard (!pendingProviderExecutedToolCallIDs.isEmpty || steeringPending), index < maxSteps - 1 else {
                                steeringEndReason = steeringPending ? .stopCondition : .finished
                                if steeringPending || !pendingProviderExecutedToolCallIDs.isEmpty {
                                    stepResults.setStoppedBy(.stopCondition)
                                }
                                try stepDeadline.throwIfTimedOut()
                                continuation.finish()
                                return
                            }
                            try stepDeadline.throwIfTimedOut()
                            continue
                        }

                        let toolExecution: AIToolExecutionBatch
                        if waitName != nil || hasPending {
                            toolExecution = try await asyncTools.execute(
                                executableCalls,
                                tools: executionToolsByName,
                                request: stepRequest,
                                pausing: index == maxSteps - 1 || !unresolvedCalls.isEmpty ||
                                    stopWhen.contains { ($0.stepLimit ?? 0) <= index + 1 },
                                canSend: step.finishReason != "interrupted",
                                toolApproval: toolApproval,
                                toolApprovalSecret: toolApprovalSecret,
                                repairToolCall: repairToolCall,
                                telemetry: toolTelemetry,
                                stepIndex: index,
                                invokeInputAvailableCallbacks: false
                            )
                        } else {
                            toolExecution = try await executeToolCalls(
                                executableCalls,
                                toolsByName: executionToolsByName,
                                request: stepRequest,
                                toolApproval: toolApproval,
                                toolApprovalSecret: toolApprovalSecret,
                                repairToolCall: repairToolCall,
                                telemetry: toolTelemetry,
                                stepIndex: index,
                                convertToolErrorsToResults: true,
                                invokeInputAvailableCallbacks: false
                            )
                        }
                        try stepDeadline.throwIfTimedOut()
                        for approvalRequest in toolExecution.approvalRequests {
                            continuation.yield(.toolApprovalRequest(approvalRequest))
                        }
                        for approvalResponse in toolExecution.approvalResponses {
                            continuation.yield(.toolApprovalResponse(approvalResponse))
                        }
                        for toolResult in toolExecution.results {
                            continuation.yield(.toolResult(toolResult))
                        }

                        var completedStep = step.toolStep(
                            index: index,
                            toolResults: toolExecution.results,
                            approvalRequests: toolExecution.approvalRequests,
                            approvalResponses: toolExecution.approvalResponses
                        )
                        completedStep.providerID = stepModel.providerID
                        completedStep.modelID = stepModel.modelID
                        if completedStep.responseMetadata.modelID == nil {
                            completedStep.responseMetadata.modelID = stepModel.modelID
                        }
                        completedStep.experimentalSteeringMessages = deliveredSteeringMessages.map(\.message)
                        steps.append(completedStep)
                        stepResults.append(completedStep)
                        await toolTelemetry.recordStepEnd(completedStep)
                        try stepDeadline.throwIfTimedOut()
                        if toolExecution.needsUserApproval
                            || hasPendingTextApproval(completedStep.toolApprovalRequests, responses: completedStep.toolApprovalResponses)
                            || !unresolvedCalls.isEmpty || executableCalls.count < candidates.count
                            || toolExecution.results.count < executableCalls.count {
                            steeringEndReason = .waitingForToolResults
                            continuation.finish()
                            return
                        }
                        if try await isStopConditionMet(stopWhen, steps: steps) {
                            steeringEndReason = .stopCondition
                            stepResults.setStoppedBy(.stopCondition)
                            try stepDeadline.throwIfTimedOut()
                            continuation.finish()
                            return
                        }
                        let stepResponseMessages = try await toResponseMessages(
                            content: completedStep.content.compactMap(\.responseMessagePart),
                            toolsByName: executionToolsByName
                        )
                        responseMessages.append(contentsOf: stepResponseMessages)
                        currentRequest = stepRequest
                        currentRequest.abortSignal = operationRequest.abortSignal
                        currentRequest.messages.append(contentsOf: stepResponseMessages)
                        try stepDeadline.throwIfTimedOut()
                        } catch {
                            if stepDeadline.hasTimedOut,
                               let durationNanoseconds = stepDeadline.durationNanoseconds {
                                throw AIError.timeout(durationNanoseconds: durationNanoseconds)
                            }
                            throw error
                        }
                    }

                    steeringEndReason = experimentalSteering?.hasPendingMessages == true ? .stopCondition : .finished
                    stepResults.setStoppedBy(.stopCondition)
                    continuation.finish()
                } catch {
                    if isCausedByAbort(error) { steeringEndReason = .aborted }
                    continuation.finish(throwing: error)
                }
            } }

            continuation.onTermination = { termination in
                if case .cancelled = termination { task.cancel() }
            }
        }
        let telemeteredStream = streamTextWithTelemetry(
            makeStream: { stream },
            operationID: "ai.streamText",
            providerID: model.providerID,
            modelID: model.modelID,
            input: languageRequestTelemetryInput(operationRequest),
            retryPolicy: .none,
            telemetry: telemetry,
            redactor: model.telemetryRedactor,
            abortSignal: operationRequest.abortSignal,
            logWarnings: false,
            onError: onError,
            onAbort: { error in try? await onAbort?(AIStreamTextAbortEvent(steps: stepResults.steps, reason: operationRequest.abortSignal?.reason ?? error.map { String(describing: $0) })) },
            reportsStepErrors: false,
            wrapLanguageModelCall: experimentalSteering == nil
        )
        return streamWithTimeout(
            telemeteredStream,
            timeoutNanoseconds: totalTimeoutNanoseconds,
            abortController: totalTimeoutController,
            timeoutLabel: "Total"
        )
    }

    public static func streamText(
        model: any LanguageModel,
        prompt: String,
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        presencePenalty: Double? = nil,
        frequencyPenalty: Double? = nil,
        seed: Int? = nil,
        maxOutputTokens: Int? = nil,
        stopSequences: [String] = [],
        responseFormat: AIResponseFormat? = nil,
        reasoning: String? = nil,
        tools: [String: JSONValue] = [:],
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        toolChoice: JSONValue? = nil,
        includeRawChunks: Bool = false,
        providerOptions: [String: JSONValue] = [:],
        extraBody: [String: JSONValue] = [:],
        headers: [String: String] = [:],
        abortSignal: AIAbortSignal? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        streamText(
            model: model,
            prompt: prompt,
            temperature: temperature,
            topP: topP,
            topK: topK,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            maxOutputTokens: maxOutputTokens,
            stopSequences: stopSequences,
            responseFormat: responseFormat,
            reasoning: reasoning,
            tools: tools,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: toolCallers,
            toolApproval: toolApproval,
            toolApprovalSecret: nil,
            repairToolCall: repairToolCall,
            toolChoice: toolChoice,
            includeRawChunks: includeRawChunks,
            providerOptions: providerOptions,
            extraBody: extraBody,
            headers: headers,
            abortSignal: abortSignal,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }

    public static func streamText(
        model: any LanguageModel,
        prompt: String,
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        presencePenalty: Double? = nil,
        frequencyPenalty: Double? = nil,
        seed: Int? = nil,
        maxOutputTokens: Int? = nil,
        stopSequences: [String] = [],
        responseFormat: AIResponseFormat? = nil,
        reasoning: String? = nil,
        tools: [String: JSONValue] = [:],
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String?,
        repairToolCall: AIToolCallRepair? = nil,
        toolChoice: JSONValue? = nil,
        includeRawChunks: Bool = false,
        providerOptions: [String: JSONValue] = [:],
        extraBody: [String: JSONValue] = [:],
        headers: [String: String] = [:],
        abortSignal: AIAbortSignal? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        let request = LanguageModelRequest(
            messages: [.user(prompt)],
            temperature: temperature,
            topP: topP,
            topK: topK,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            maxOutputTokens: maxOutputTokens,
            stopSequences: stopSequences,
            responseFormat: responseFormat,
            reasoning: reasoning,
            tools: tools,
            toolChoice: toolChoice,
            includeRawChunks: includeRawChunks,
            providerOptions: providerOptions,
            extraBody: extraBody,
            headers: headers,
            abortSignal: abortSignal
        )

        if executableTools.isEmpty && prepareStep == nil && experimentalSteering == nil {
            return streamText(
                model: model,
                request: request,
                timeoutNanoseconds: timeoutNanoseconds,
                timeout: timeout,
                retryPolicy: retryPolicy,
                streamRetries: streamRetries,
                telemetry: telemetry,
                onStepError: onStepError,
                onError: onError,
                onAbort: onAbort
            )
        }

        return streamText(
            model: model,
            request: request,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: toolCallers,
            toolApproval: toolApproval,
            toolApprovalSecret: toolApprovalSecret,
            repairToolCall: repairToolCall,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }

    public static func streamText<FinalOutput: Sendable, PartialOutput: Sendable>(
        model: any LanguageModel,
        request: LanguageModelRequest,
        output: AIOutput<FinalOutput, PartialOutput>,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        jsonInstruction: AIJSONInstruction? = nil,
        repairText: (@Sendable (AIObjectRepairContext) async throws -> String?)? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error> {
        if experimentalSteering != nil || onStepError != nil || onError != nil || onAbort != nil {
            let stepResults = AISteeringStepResults()
            let languageStream = AISteeringContext.$streamResults.withValue(stepResults) {
                streamText(model: model, request: output.requestForOutput(request, jsonInstruction), timeoutNanoseconds: timeoutNanoseconds, timeout: timeout, retryPolicy: retryPolicy, streamRetries: streamRetries, telemetry: telemetry, experimentalSteering: experimentalSteering, onStepError: onStepError, onError: onError, onAbort: onAbort)
            }
            return mapStructuredLanguageStreamToOutputStream(languageStream, output: output, providerID: model.providerID, repairText: repairText, stepResults: stepResults)
        }
        if let timeoutNanoseconds, timeoutNanoseconds == 0 {
            return failingPartStream(AIError.invalidArgument(
                argument: "timeoutNanoseconds",
                message: "timeoutNanoseconds must be greater than zero."
            ))
        }
        if let validationError = validateStreamTimeoutConfiguration(timeout) {
            return failingPartStream(validationError)
        }
        if let streamRetries, streamRetries < 0 {
            return failingPartStream(AIError.invalidArgument(
                argument: "streamRetries",
                message: "streamRetries must be greater than or equal to zero."
            ))
        }

        let totalTimeoutNanoseconds = minimumTimeoutNanoseconds(
            timeout?.totalNanoseconds,
            timeoutNanoseconds
        )
        let stepTimeoutNanoseconds = timeout?.stepNanoseconds
        let totalTimeoutController = totalTimeoutNanoseconds.map { _ in AIAbortController() }
        let stepTimeoutController = stepTimeoutNanoseconds.map { _ in AIAbortController() }
        let semanticTimeoutController = timeout?.firstChunkNanoseconds != nil
            || timeout?.chunkNanoseconds != nil
            ? AIAbortController()
            : nil
        var requestWithTimeoutSignals = request
        requestWithTimeoutSignals.abortSignal = mergeAbortSignals(
            request.abortSignal,
            totalTimeoutController?.signal,
            stepTimeoutController?.signal,
            semanticTimeoutController?.signal
        )
        let operationRequest = requestWithTimeoutSignals
        let outputStream = outputStreamWithRetries(
            streamRetries: streamRetries, retryPolicy: retryPolicy, abortSignal: operationRequest.abortSignal
        ) {
            AIDeprecationLogging.$suppressObjectWarnings.withValue(true) {
                output.streamFromRequest(
                    model,
                    operationRequest,
                    nil,
                    retryPolicy,
                    telemetry,
                    jsonInstruction,
                    repairText
                )
            }
        }
        let semanticTimedStream = streamWithSemanticOutputTimeouts(
            outputStream,
            firstChunkNanoseconds: timeout?.firstChunkNanoseconds,
            chunkNanoseconds: timeout?.chunkNanoseconds,
            abortController: semanticTimeoutController
        )
        let stepTimedStream = streamWithTimeout(
            semanticTimedStream,
            timeoutNanoseconds: stepTimeoutNanoseconds,
            abortController: stepTimeoutController,
            timeoutLabel: "Step"
        )
        return streamWithTimeout(
            stepTimedStream,
            timeoutNanoseconds: totalTimeoutNanoseconds,
            abortController: totalTimeoutController,
            timeoutLabel: "Total"
        )
    }

    public static func streamText<FinalOutput: Sendable, PartialOutput: Sendable>(
        model: any LanguageModel,
        request: LanguageModelRequest,
        output: AIOutput<FinalOutput, PartialOutput>,
        executableTools: [AITool],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        jsonInstruction: AIJSONInstruction? = nil,
        repairText: (@Sendable (AIObjectRepairContext) async throws -> String?)? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error> {
        streamText(
            model: model,
            request: request,
            output: output,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: toolCallers,
            toolApproval: toolApproval,
            toolApprovalSecret: nil,
            repairToolCall: repairToolCall,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            jsonInstruction: jsonInstruction,
            repairText: repairText,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }

    public static func streamText<FinalOutput: Sendable, PartialOutput: Sendable>(
        model: any LanguageModel,
        request: LanguageModelRequest,
        output: AIOutput<FinalOutput, PartialOutput>,
        executableTools: [AITool],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolCallers: AIToolCallerRouting = [:],
        toolApproval: AIToolApproval? = nil,
        toolApprovalSecret: String?,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        jsonInstruction: AIJSONInstruction? = nil,
        repairText: (@Sendable (AIObjectRepairContext) async throws -> String?)? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error> {
        let outputRequest = output.requestForOutput(request, jsonInstruction)
        let stepResults = AISteeringStepResults()
        let languageStream = AISteeringContext.$streamResults.withValue(stepResults) {
            streamText(
            model: model,
            request: outputRequest,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: toolCallers,
            toolApproval: toolApproval,
            toolApprovalSecret: toolApprovalSecret,
            repairToolCall: repairToolCall,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
            )
        }
        return mapStructuredLanguageStreamToOutputStream(
            languageStream,
            output: output,
            providerID: model.providerID,
            repairText: repairText,
            stepResults: stepResults
        )
    }

    public static func streamText<FinalOutput: Sendable, PartialOutput: Sendable>(
        model: any LanguageModel,
        prompt: String,
        output: AIOutput<FinalOutput, PartialOutput>,
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        presencePenalty: Double? = nil,
        frequencyPenalty: Double? = nil,
        seed: Int? = nil,
        maxOutputTokens: Int? = nil,
        stopSequences: [String] = [],
        reasoning: String? = nil,
        providerOptions: [String: JSONValue] = [:],
        extraBody: [String: JSONValue] = [:],
        headers: [String: String] = [:],
        abortSignal: AIAbortSignal? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil,
        jsonInstruction: AIJSONInstruction? = nil,
        repairText: (@Sendable (AIObjectRepairContext) async throws -> String?)? = nil,
        experimentalSteering: AISteering? = nil,
        onStepError: AIGenerateTextOnStepError? = nil,
        onError: AIGenerationOnError? = nil,
        onAbort: AIStreamTextOnAbort? = nil
    ) -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error> {
        streamText(
            model: model,
            request: LanguageModelRequest(
                messages: [.user(prompt)],
                temperature: temperature,
                topP: topP,
                topK: topK,
                presencePenalty: presencePenalty,
                frequencyPenalty: frequencyPenalty,
                seed: seed,
                maxOutputTokens: maxOutputTokens,
                stopSequences: stopSequences,
                reasoning: reasoning,
                providerOptions: providerOptions,
                extraBody: extraBody,
                headers: headers,
                abortSignal: abortSignal
            ),
            output: output,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry,
            jsonInstruction: jsonInstruction,
            repairText: repairText,
            experimentalSteering: experimentalSteering,
            onStepError: onStepError,
            onError: onError,
            onAbort: onAbort
        )
    }
}


// Source-compatible overloads preserve the public signatures released in 1.7.0.
extension AI {
    public static func streamText(
        model: any LanguageModel,
        request: LanguageModelRequest,
        executableTools: [AITool],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolApproval: AIToolApproval? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        streamText(
            model: model,
            request: request,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: [:],
            toolApproval: toolApproval,
            repairToolCall: repairToolCall,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry
        )
    }

    public static func streamText(
        model: any LanguageModel,
        prompt: String,
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        presencePenalty: Double? = nil,
        frequencyPenalty: Double? = nil,
        seed: Int? = nil,
        maxOutputTokens: Int? = nil,
        stopSequences: [String] = [],
        responseFormat: AIResponseFormat? = nil,
        reasoning: String? = nil,
        tools: [String: JSONValue] = [:],
        executableTools: [AITool] = [],
        maxSteps: Int = 5,
        stopWhen: [AIStopCondition] = [],
        prepareStep: AIPrepareStep? = nil,
        toolApproval: AIToolApproval? = nil,
        repairToolCall: AIToolCallRepair? = nil,
        toolChoice: JSONValue? = nil,
        includeRawChunks: Bool = false,
        providerOptions: [String: JSONValue] = [:],
        extraBody: [String: JSONValue] = [:],
        headers: [String: String] = [:],
        abortSignal: AIAbortSignal? = nil,
        timeoutNanoseconds: UInt64? = nil,
        timeout: AIStreamTimeoutConfiguration? = nil,
        retryPolicy: AIRetryPolicy = .default,
        streamRetries: Int? = nil,
        telemetry: Telemetry.Options? = nil
    ) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        streamText(
            model: model,
            prompt: prompt,
            temperature: temperature,
            topP: topP,
            topK: topK,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            maxOutputTokens: maxOutputTokens,
            stopSequences: stopSequences,
            responseFormat: responseFormat,
            reasoning: reasoning,
            tools: tools,
            executableTools: executableTools,
            maxSteps: maxSteps,
            stopWhen: stopWhen,
            prepareStep: prepareStep,
            toolCallers: [:],
            toolApproval: toolApproval,
            repairToolCall: repairToolCall,
            toolChoice: toolChoice,
            includeRawChunks: includeRawChunks,
            providerOptions: providerOptions,
            extraBody: extraBody,
            headers: headers,
            abortSignal: abortSignal,
            timeoutNanoseconds: timeoutNanoseconds,
            timeout: timeout,
            retryPolicy: retryPolicy,
            streamRetries: streamRetries,
            telemetry: telemetry
        )
    }
}


private func outputStreamWithRetries<FinalOutput: Sendable, PartialOutput: Sendable>(
    streamRetries: Int?,
    retryPolicy: AIRetryPolicy,
    abortSignal: AIAbortSignal?,
    makeStream: @escaping @Sendable () -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error>
) -> AsyncThrowingStream<AIOutputStreamPart<FinalOutput, PartialOutput>, Error> {
    guard let streamRetries, streamRetries > 0 else {
        return makeStream()
    }

    return AsyncThrowingStream { continuation in
        let task = Task {
            var retryCount = 0
            var backoff = retryPolicy.initialDelayNanoseconds

            do {
                while true {
                    var receivedPart = false
                    var responseHeaders: [String: String] = [:]
                    var bufferedFailureTail: [AIOutputStreamPart<FinalOutput, PartialOutput>] = []
                    var isBufferingFailureTail = false

                    do {
                        for try await part in makeStream() {
                            try Task.checkCancellation()
                            receivedPart = true
                            if case let .raw(.responseMetadata(metadata)) = part {
                                responseHeaders = metadata.headers
                            }
                            if retryCount < streamRetries,
                               isBufferingFailureTail || part.isRetryableProviderStreamError {
                                isBufferingFailureTail = true
                                bufferedFailureTail.append(part)
                            } else {
                                continuation.yield(part)
                            }
                        }

                        for part in bufferedFailureTail {
                            continuation.yield(part)
                        }
                        continuation.finish()
                        return
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        guard receivedPart,
                              !bufferedFailureTail.isEmpty,
                              retryCount < streamRetries else {
                            for part in bufferedFailureTail {
                                continuation.yield(part)
                            }
                            throw error
                        }
                        retryCount += 1
                        let delay = retryHeaderDelayNanoseconds(from: responseHeaders, exponentialBackoffDelay: backoff) ?? backoff
                        try await sleep(nanoseconds: delay, abortSignal: abortSignal)
                        backoff = nextDelay(current: backoff, policy: retryPolicy)
                    }
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }

        continuation.onTermination = { _ in task.cancel() }
    }
}

private extension AIOutputStreamPart {
    var isRetryableProviderStreamError: Bool {
        guard case let .raw(part) = self else { return false }
        return part.streamProviderError?.isRetryable == true
    }
}
