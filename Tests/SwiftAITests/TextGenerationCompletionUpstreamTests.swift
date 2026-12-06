import SwiftAI
import SwiftAIProvider

@Test func toolLoopAgentExposesSettingsAsAValue() {
    let model = SteeringFixtureModel(stream: { _, _ in })
    let weather = steeringWeatherTool { _ in ["city": "Paris"] }
    let agent = AIToolLoopAgent(
        id: "test-agent", model: model, instructions: "INSTRUCTIONS",
        executableTools: [weather], requestOptions: AIChatRequestOptions(temperature: 0.5),
        retryPolicy: .none
    )
    var snapshot = agent.settings
    #expect(snapshot.id == "test-agent")
    #expect(snapshot.model.modelID == model.modelID)
    #expect(snapshot.instructions == "INSTRUCTIONS")
    #expect(snapshot.executableTools.map(\.name) == [weather.name])
    #expect(snapshot.requestOptions.temperature == 0.5)
    snapshot.instructions = "updated"
    #expect(agent.settings.instructions == "INSTRUCTIONS")
}
import Testing

// ai@7.0.184, packages/ai/src/generate-text/stopped-by.{test,test-d}.ts.
@Suite struct TextGenerationCompletionUpstreamTests {
    @Test(arguments: StopScenario.allCases, [false, true])
    func reportsAllFourExits(_ scenario: StopScenario, streaming: Bool) async throws {
        let model = ReleasedTextFixture(scenario.responses)
        let recorder = TextCompletionRecorder()
        let request = scenario.request
        let tools = scenario.executableTools
        let stop = [.isStepCount(scenario == .stepLimit ? 2 : 5)] as [AIStopCondition]
        if streaming {
            let result = AI.streamTextResult(
                model: model, request: request, executableTools: tools, stopWhen: stop,
                retryPolicy: .none, onEnd: { await recorder.ended($0) }
            )
            var terminalReason: String?
            var toolCalls: [AIToolCall] = []
            for try await part in result.parts {
                switch part {
                case let .finish(reason, _), let .finishMetadata(reason, _, _): terminalReason = reason
                case let .toolCall(call): toolCalls.append(call)
                default: break
                }
            }
            let typedReason: AITextStoppedBy = try await result.stoppedBy
            let end: AIStreamTextEndEvent = try await result.completion
            #expect(typedReason == scenario.expectedReason)
            #expect(end.stoppedBy == scenario.expectedReason)
            #expect(terminalReason == scenario.terminal.finishReason)
            #expect(end.finishReason == terminalReason)
            #expect(await recorder.streamEnds == [end])
            #expect(toolCalls.map(\.id) == scenario.responses.prefix(scenario.modelCalls).flatMap { $0.toolCalls.map(\.id) })
        } else {
            let result = try await AI.generateText(
                model: model, request: request, executableTools: tools, stopWhen: stop,
                retryPolicy: .none, onWarning: nil, onEnd: { await recorder.ended($0) }
            )
            let typedReason: AITextStoppedBy? = result.stoppedBy
            #expect(typedReason == scenario.expectedReason)
            #expect(await recorder.generateEnds == [scenario.expectedReason])
            #expect(result.finishReason == scenario.terminal.finishReason)
        }
        #expect(await model.trace.requests.count == scenario.modelCalls)
    }

    @Test(arguments: [true, false])
    func rejectsFinishSignalsWhenAbortedDuringOrAfterAStep(_ duringStep: Bool) async throws {
        let controller = AIAbortController()
        let recorder = TextCompletionRecorder(abortAfterStep: duringStep ? nil : controller)
        let model = ReleasedTextFixture([completionToolCall(), completionText("It is sunny.")])
        let tool = steeringWeatherTool { _ in
            if duringStep { controller.abort(reason: "aborted") }
            return "sunny"
        }
        let result = AI.streamTextResult(
            model: model, request: .init(messages: [.user(steeringQuestion)], abortSignal: controller.signal),
            executableTools: [tool], stopWhen: [.isStepCount(5)], retryPolicy: .none,
            telemetry: .init(integrations: [recorder]), onEnd: { await recorder.ended($0) }
        )
        await #expect {
            for try await _ in result.parts {}
        } throws: { error in String(describing: error).contains("aborted") }
        await #expect {
            _ = try await result.completion
        } throws: { error in String(describing: error).contains("aborted") }
        await #expect {
            _ = try await result.stoppedBy
        } throws: { error in String(describing: error).contains("aborted") }
        #expect(await recorder.streamEnds.isEmpty)
    }

    @Test func agentMarksItsTwentyStepDefaultLimit() async throws {
        let model = ReleasedTextFixture(Array(repeating: completionToolCall(), count: 21))
        let agent = AIToolLoopAgent(model: model, executableTools: [steeringWeatherTool { _ in "sunny" }], retryPolicy: .none)
        let result = try await agent.generate(prompt: steeringQuestion)
        #expect(result.steps.count == 20)
        #expect(result.stoppedBy == .stopCondition)
        #expect(await model.trace.requests.count == 20)
    }

    @Test func structuredOutputKeepsLoopExit() async throws {
        let request = LanguageModelRequest(messages: [.user(steeringQuestion)])
        let result = try await AI.generateText(
            model: ReleasedTextFixture([completionToolCall(), completionToolCall()]),
            request: request, output: Output.text(),
            executableTools: [steeringWeatherTool { _ in "sunny" }],
            stopWhen: [.isStepCount(2)], retryPolicy: .none
        )
        #expect(result.textResult.steps.count == 2)
        #expect(result.stoppedBy == .stopCondition)
    }
}

enum StopScenario: CaseIterable, Sendable {
    case answer, afterTool, stepLimit, noExecutor, clientApproval, providerApproval, length, interrupted

    var responses: [TextGenerationResult] {
        switch self {
        case .answer: [completionText("It is sunny.")]
        case .afterTool: [completionToolCall(), completionText("It is sunny.")]
        case .stepLimit: Array(repeating: completionToolCall(), count: 3)
        case .noExecutor, .clientApproval: [completionToolCall()]
        case .providerApproval: [
            .init(text: "", finishReason: "tool-calls", usage: steeringUsage(10),
                toolCalls: [.init(id: "mcp-call-1", name: "mcp_tool", arguments: #"{ "query": "test" }"#, providerExecuted: true)],
                toolApprovalRequests: [.init(id: "mcp-approval-1", toolName: "mcp_tool",
                    arguments: #"{ "query": "test" }"#, toolCallID: "mcp-call-1")],
                rawValue: [:])
        ]
        case .length: [completionToolCall(reason: "length")]
        case .interrupted: [.init(text: "It is", finishReason: "interrupted", usage: steeringUsage(10), rawValue: [:])]
        }
    }

    var executableTools: [AITool] {
        switch self {
        case .afterTool, .stepLimit, .length: [steeringWeatherTool { _ in "sunny" }]
        case .clientApproval: [AITool(name: "weather", parameters: steeringWeatherTool { _ in "sunny" }.parameters,
            needsApproval: { _, _ in true }, execute: { _ in "sunny" })]
        default: []
        }
    }

    var request: LanguageModelRequest {
        var request = LanguageModelRequest(messages: [.user(steeringQuestion)])
        if self == .noExecutor {
            request.tools["weather"] = steeringWeatherTool { _ in "sunny" }.schema
        } else if self == .providerApproval {
            request.tools["mcp_tool"] = [
                "type": "provider", "id": "test.mcp_tool", "isProviderExecuted": true,
                "inputSchema": ["type": "object", "properties": ["query": ["type": "string"]]], "args": [:]
            ]
        }
        return request
    }

    var modelCalls: Int { self == .afterTool || self == .stepLimit ? 2 : 1 }
    var terminal: TextGenerationResult { responses[modelCalls - 1] }
    var expectedReason: AITextStoppedBy {
        switch self {
        case .stepLimit: .stopCondition
        case .noExecutor: .toolWithoutExecute
        case .clientApproval, .providerApproval: .approval
        default: .model
        }
    }
}

private actor TextCompletionRecorder: Telemetry.Integration {
    var streamEnds: [AIStreamTextEndEvent] = []
    var generateEnds: [AITextStoppedBy?] = []
    let abortAfterStep: AIAbortController?

    init(abortAfterStep: AIAbortController? = nil) { self.abortAfterStep = abortAfterStep }

    func ended(_ event: AIStreamTextEndEvent) { streamEnds.append(event) }
    func ended(_ result: TextGenerationResult) { generateEnds.append(result.stoppedBy) }
    func record(_ event: Telemetry.Event) async {
        if event.kind == .stepEnd { abortAfterStep?.abort(reason: "aborted") }
    }
}

func completionText(_ text: String, warnings: [AIWarning] = []) -> TextGenerationResult {
    .init(text: text, finishReason: "stop", usage: steeringUsage(10), rawValue: [:], warnings: warnings)
}

func completionToolCall(reason: String = "tool-calls") -> TextGenerationResult {
    .init(text: "", finishReason: reason, usage: steeringUsage(10), toolCalls: [steeringWeatherCall], rawValue: [:])
}

struct ReleasedTextFixture: LanguageModel {
    let providerID = "mock-provider"
    let modelID = "mock-model-id"
    let supportedURLs: [String: [AISupportedURLPattern]] = ["*/*": [.init { _ in true }], "image/*": [.init { _ in true }]]
    let trace: Trace

    init(_ responses: [TextGenerationResult]) { trace = Trace(responses) }

    func generate(_ request: LanguageModelRequest) async throws -> TextGenerationResult {
        try await trace.respond(request)
    }

    actor Trace {
        let responses: [TextGenerationResult]
        private(set) var requests: [LanguageModelRequest] = []

        init(_ responses: [TextGenerationResult]) { self.responses = responses }

        func respond(_ request: LanguageModelRequest) throws -> TextGenerationResult {
            defer { requests.append(request) }
            guard requests.count < responses.count else {
                throw AIError.invalidResponse(provider: "mock-provider", message: "The test fixture has no further result.")
            }
            return responses[requests.count]
        }
    }
}
