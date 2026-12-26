import Foundation
import SwiftAIProvider

/// A run owns its background jobs. Only results completed before the next
/// model step can enter that step's tool messages.
actor AIAsyncToolExecution {
    private let controller = AIAbortController()
    private var tasks: [String: Task<Void, Never>] = [:]
    private var ready: [AIToolResult] = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var failure: (any Error)?

    nonisolated func cancel() {
        controller.abort(reason: "Tool execution ended", reasonName: "AbortError")
        Task { await cancelTasks() }
    }

    private func cancelTasks() {
        for task in tasks.values { task.cancel() }
        wake()
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }

    private func wait(seconds: Double?, signal: AIAbortSignal?) async throws {
        try check(signal)
        let cancellation = signal?.addAbortHandler { _ in self.cancel() }
        defer { cancellation?.cancel() }
        let timeout = seconds.map { seconds in
            Task {
                do { try await Task.sleep(nanoseconds: UInt64(min(seconds, 86400) * 1_000_000_000)) }
                catch { return }
                wake()
            }
        }
        defer { timeout?.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if tasks.isEmpty || controller.signal.isAborted {
                    continuation.resume()
                } else {
                    waiter = continuation
                }
            }
        } onCancel: { self.cancel() }
        try check(signal)
    }

    private func check(_ signal: AIAbortSignal?) throws {
        if let failure { throw failure }
        try signal?.throwIfAborted()
        try controller.signal.throwIfAborted()
        try Task.checkCancellation()
    }

    private func completed(_ id: String, result: Result<AIToolExecutionBatch, Error>) {
        tasks.removeValue(forKey: id)
        switch result {
        case let .success(batch): ready += batch.results
        case let .failure(error):
            if failure == nil { failure = error }
            cancel()
        }
        wake()
    }

    func execute(
        _ calls: [AIToolCall], tools: [String: AITool], request: LanguageModelRequest,
        pausing: Bool, canSend: Bool, toolApproval: AIToolApproval?, toolApprovalSecret: String?,
        repairToolCall: AIToolCallRepair?, telemetry: AIToolLoopTelemetryContext?, stepIndex: Int,
        invokeInputAvailableCallbacks: Bool = true
    ) async throws -> AIToolExecutionBatch {
        let declaration = request.tools.first { $0.value["id"] == "anthropic.wait_20261101" }
        let name = declaration?.key
        let stopping = pausing || declaration == nil || toolApproval != nil || calls.contains { tools[$0.name]?.needsApproval != nil }
        let started = DispatchTime.now().uptimeNanoseconds
        let waitCalls = calls.filter { $0.name == name }
        let signal = request.abortSignal
        if canSend && stopping {
            while !tasks.isEmpty { try await wait(seconds: nil, signal: signal) }
        } else if canSend && name != nil && ready.isEmpty && !tasks.isEmpty && calls.count == waitCalls.count {
            var limit = declaration?.value["args"]?["maxWaitSeconds"]?.doubleValue
            for call in waitCalls {
                let input = try toolArguments(from: call)
                if let seconds = input["timeout_seconds"] {
                    guard let amount = seconds.doubleValue, amount.isFinite, amount >= 0 else {
                        throw AIError.invalidArgument(argument: "timeout_seconds", message: "Expected a non-negative wait timeout.")
                    }
                    limit = min(limit ?? amount, amount)
                }
            }
            if limit != 0 { try await wait(seconds: limit, signal: signal) }
        }
        try check(signal)
        var batch = AIToolExecutionBatch()
        let late = canSend ? ready : []
        if canSend { ready.removeAll() }
        let limit = request.toolCallConcurrency ?? Int.max
        guard limit > 0 else { throw AIError.invalidArgument(argument: "toolCallConcurrency", message: "toolCallConcurrency must be >= 1") }
        let execute: @Sendable ([AIToolCall], LanguageModelRequest) async throws -> AIToolExecutionBatch = { calls, input in
            try await executeToolCalls(calls, toolsByName: tools, request: input, toolApproval: toolApproval,
                toolApprovalSecret: toolApprovalSecret, repairToolCall: repairToolCall, telemetry: telemetry,
                stepIndex: stepIndex, convertToolErrorsToResults: true, invokeInputAvailableCallbacks: invokeInputAvailableCallbacks)
        }
        var foreground: [AIToolCall] = []
        for call in calls where call.name != name {
            try check(signal)
            let caller = call.providerMetadata["anthropic"]?["caller"]?["type"]?.stringValue
            if !stopping && tools[call.name]?.providerOptions["anthropic"]?["async"] == true && (caller == nil || caller == "direct") {
                while tasks.count >= limit { try await wait(seconds: nil, signal: signal) }
                var input = request
                input.abortSignal = mergeAbortSignals(signal, controller.signal)
                let background = input
                tasks[call.id] = Task {
                    do { completed(call.id, result: .success(try await execute([call], background))) }
                    catch { completed(call.id, result: .failure(error)) }
                }
                batch.results.append(.init(toolCallID: call.id, toolName: call.name,
                    result: .string("\(call.name) (\(call.id)) is still running."),
                    providerMetadata: ["anthropic": ["status": "running"]]))
            } else {
                foreground.append(call)
            }
        }
        if !foreground.isEmpty {
            while tasks.count >= limit { try await wait(seconds: nil, signal: signal) }
            var input = request
            if request.toolCallConcurrency != nil { input.toolCallConcurrency = limit - tasks.count }
            input.abortSignal = mergeAbortSignals(signal, controller.signal)
            let results = try await execute(foreground, input)
            try check(signal)
            batch.results += results.results
            batch.needsUserApproval = results.needsUserApproval
            batch.approvalRequests = results.approvalRequests
            batch.approvalResponses = results.approvalResponses
        }
        if !waitCalls.isEmpty {
            let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            let text = !late.isEmpty ? "A result arrived." : tasks.isEmpty ? "No call is running." : "No news. The wait ended after \(elapsed) seconds."
            for call in waitCalls {
                batch.results.append(.init(toolCallID: call.id, toolName: call.name, result: .string(text)))
            }
        }
        try check(signal)
        batch.results += late
        return batch
    }

    var hasPending: Bool { !tasks.isEmpty || !ready.isEmpty }
}
