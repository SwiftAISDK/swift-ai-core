import Foundation
import Testing
import SwiftAIProvider
@testable import SwiftAI

private func asyncRequest() -> LanguageModelRequest {
    var request = LanguageModelRequest(messages: [.user("Build")],
        tools: ["wait": ["type": "provider", "id": "anthropic.wait_20261101", "args": ["maxWaitSeconds": 1]]])
    request.toolCallConcurrency = 1
    return request
}

private func buildCall(_ id: String, _ name: String = "build") -> AIToolCall {
    .init(id: id, name: name, arguments: "{}")
}

private func backgroundTool(_ execute: @escaping @Sendable (String) async throws -> JSONValue) -> AITool {
    AITool(name: "build", parameters: ["type": "object"], providerOptions: ["anthropic": ["async": true]],
           executeWithContext: { _, context in try await execute(context.toolCallID ?? "missing") }) { _ in "built" }
}

@Suite(.timeLimit(.minutes(1))) struct AsyncToolReleaseTests {
    @Test(arguments: [true, false]) func concurrencyCoversFollowingForegroundTool(_ streaming: Bool) async throws {
        let trace = SteeringTestTrace(), started = AIAbortController(), release = AIAbortController()
        let build = backgroundTool { id in
            await trace.executeTool(.string(id + ":start"))
            started.abort()
            _ = await release.signal.waitUntilAborted()
            await trace.executeTool(.string(id + ":end"))
            return "built"
        }
        let list = AITool(name: "list", parameters: ["type": "object"]) { _ in
            await trace.executeTool("list")
            return "listed"
        }
        let model = ReleasedTextFixture([
            .init(text: "", finishReason: "tool-calls", toolCalls: [buildCall("a"), buildCall("b")], rawValue: [:]),
            .init(text: "", finishReason: "tool-calls", toolCalls: [buildCall("c", "list")], rawValue: [:])
        ])
        let task = Task {
            if streaming {
                let result = AI.streamTextResult(model: model, request: asyncRequest(), executableTools: [build, list],
                    stopWhen: [.isStepCount(2)], retryPolicy: .none)
                try await result.consumeStream()
            } else {
                _ = try await AI.generateText(model: model, request: asyncRequest(), executableTools: [build, list],
                    stopWhen: [.isStepCount(2)], retryPolicy: .none)
            }
        }
        _ = await started.signal.waitUntilAborted()
        #expect(await trace.toolInputs == ["a:start"])
        release.abort()
        try await task.value
        #expect(await trace.toolInputs == ["a:start", "a:end", "b:start", "b:end", "list"])
        #expect(await model.trace.requests.count == 2)
    }

    @Test func abortBehindUnresponsiveBackgroundTool() async throws {
        let trace = SteeringTestTrace(), started = AIAbortController(), release = AIAbortController(), abort = AIAbortController()
        let build = backgroundTool { _ in
            started.abort()
            _ = await release.signal.waitUntilAborted()
            return "built"
        }
        let list = AITool(name: "list", parameters: ["type": "object"]) { _ in
            await trace.executeTool("unexpected")
            return "listed"
        }
        let model = ReleasedTextFixture([.init(text: "", finishReason: "tool-calls",
            toolCalls: [buildCall("a"), buildCall("b", "list")], rawValue: [:])])
        let task = Task {
            var request = asyncRequest()
            request.abortSignal = abort.signal
            return try await AI.generateText(model: model, request: request, executableTools: [build, list], retryPolicy: .none)
        }
        _ = await started.signal.waitUntilAborted()
        abort.abort(reason: "stop")
        await #expect(throws: AIAbortError.self) { try await task.value }
        release.abort()
        #expect(await trace.toolInputs.isEmpty)
    }

    @Test(arguments: [true, false]) func invalidContext(_ streaming: Bool) async throws {
        let trace = SteeringTestTrace()
        var request = asyncRequest()
        request.toolContexts = ["build": ["label": ""]]
        var build = backgroundTool { _ in await trace.executeTool("unexpected"); return "bad" }
        build.contextSchema = ["type": "object", "properties": ["label": ["type": "string", "minLength": 1]]]
        let list = AITool(name: "list", parameters: ["type": "object"]) { _ in
            await trace.executeTool("list")
            return "listed"
        }
        let model = ReleasedTextFixture([.init(text: "", finishReason: "tool-calls",
            toolCalls: [buildCall("a"), buildCall("b", streaming ? "list" : "build")], rawValue: [:]), completionText("done")])
        if streaming {
            let result = AI.streamTextResult(model: model, request: request, executableTools: [build, list],
                retryPolicy: .none, onError: { await trace.error($0) })
            try await result.consumeStream()
            #expect(await trace.errors.count == 1)
            #expect(await trace.errors.first is AITypeValidationError)
            #expect(await trace.toolInputs == ["list"])
        } else {
            await #expect(throws: AITypeValidationError.self) {
                try await AI.generateText(model: model, request: request, executableTools: [build, list], retryPolicy: .none)
            }
            #expect(await trace.toolInputs.isEmpty)
            #expect(await model.trace.requests.count == 1)
        }
    }

    @Test func duplicateFinishExecutesOnce() async throws {
        let trace = SteeringTestTrace()
        let model = SteeringFixtureModel(stream: { _, output in
            output.yield(.toolCall(buildCall("a", "increment")))
            output.yield(.finish(reason: "tool-calls", usage: nil))
            output.yield(.finish(reason: "tool-calls", usage: nil))
        })
        let tool = AITool(name: "increment", parameters: ["type": "object"]) { _ in await trace.executeTool("one"); return "done" }
        var count = 0
        for try await part in AI.streamText(model: model, request: .init(messages: [.user("increment")]),
                                            executableTools: [tool], maxSteps: 1, retryPolicy: .none) {
            if case .toolResult = part { count += 1 }
        }
        #expect(count == 1)
        #expect(await trace.toolInputs == ["one"])
    }
}
