import Foundation
import SwiftAI
import SwiftAIProvider
@testable import SwiftAIProviderUtilities
import SwiftAITransport
import Testing

// ai@7.0.184, generate-text/on-warning.test.ts, stream-language-model-call.test.ts,
// and prompt/convert-to-language-model-prompt.test.ts.
@Suite struct TextWarningsUpstreamTests {
    private let providerWarning = AIWarning(type: "other", message: "Provider note")
    private let imageWarning = AIWarning(type: "deprecated", setting: "\"image\" content part",
        message: "The \"image\" content part type is deprecated. Use a \"file\" part with mediaType: 'image' (or a more specific image/* subtype) instead.")
    private let imagePrompt = AIMessage(role: .user, content: [
        .text("What is in this image?"), .imageURL("data:image/png;base64,AQID")
    ])

    @Test(arguments: [false, true], [false, true])
    func routesProviderWarningsToTheRequestedLogger(_ streaming: Bool, custom: Bool) async throws {
        let global = TextWarningRecorder()
        let callback = TextWarningRecorder()
        let model = ReleasedTextFixture([completionText("It is sunny.", warnings: [providerWarning])])
        let expected = AIWarningLogEvent(warnings: [providerWarning], providerID: model.providerID, modelID: model.modelID)
        let handler: AICallback<AIWarningLogEvent> = { event in await callback.logWarnings(event) }
        try await AIWarningLogging.withLogger(global) {
            try await run(model: model, streaming: streaming, handler: custom ? handler : nil)
        }
        #expect(await global.values == (custom ? [] : [expected]))
        #expect(await callback.values == (custom ? [expected] : []))
    }

    @Test(arguments: [false, true])
    func collectsPromptDeprecationPerStepAndInResult(_ streaming: Bool) async throws {
        let global = TextWarningRecorder()
        let callback = TextWarningRecorder()
        let model = ReleasedTextFixture([completionToolCall(), completionText("A red square.")])
        let steps = TextWarningTelemetry()
        let tool = steeringWeatherTool { _ in "sunny" }
        try await AIWarningLogging.withLogger(global) {
            let request = LanguageModelRequest(messages: [imagePrompt])
            let telemetry = Telemetry.Options(integrations: [steps])
            if streaming {
                let parts = AI.streamText(model: model, request: request, executableTools: [tool],
                    stopWhen: [.isStepCount(5)], retryPolicy: .none, telemetry: telemetry,
                    onWarning: { await callback.logWarnings($0) })
                var starts: [[AIWarning]] = []
                for try await part in parts { if case let .streamStart(warnings) = part { starts.append(warnings) } }
                #expect(starts == [[imageWarning], [imageWarning]])
            } else {
                let result = try await AI.generateText(model: model, request: request, executableTools: [tool],
                    stopWhen: [.isStepCount(5)], retryPolicy: .none, telemetry: telemetry,
                    onWarning: { await callback.logWarnings($0) })
                #expect(result.steps.map(\.warnings) == [[imageWarning], [imageWarning]])
                #expect(result.warnings == [imageWarning, imageWarning])
            }
        }
        #expect(await steps.events.filter { $0.kind == .stepEnd }.map(\.warnings) == [[imageWarning], [imageWarning]])
        #expect(await callback.values == [.init(warnings: [imageWarning]), .init(warnings: [imageWarning])])
        #expect(await global.values.isEmpty)
    }

    @Test(arguments: [false, true])
    func leavesWarningCallbackIdleForWarningFreeSteps(_ streaming: Bool) async throws {
        let model = ReleasedTextFixture([completionToolCall(), completionText("It is sunny.")])
        let recorder = TextWarningRecorder()
        try await run(model: model, streaming: streaming, tools: [steeringWeatherTool { _ in "sunny" }],
            handler: { await recorder.logWarnings($0) })
        #expect(await recorder.values.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func syncAndAsyncCallbackFailuresPreserveOutput(_ streaming: Bool, suspending: Bool) async throws {
        let recorder = TextWarningRecorder()
        let telemetry = TextWarningTelemetry()
        let model = ReleasedTextFixture([completionText("A red square.", warnings: [providerWarning])])
        try await run(model: model, streaming: streaming, messages: [imagePrompt],
            telemetry: .init(integrations: [telemetry]), handler: { event in
                await recorder.logWarnings(event)
                if suspending { await Task.yield() }
                throw WarningFixtureFailure.callback
            })
        let events = await telemetry.events
        #expect(events.last?.kind == .end)
        #expect(events.last?.warnings == [imageWarning, providerWarning])
        #expect(events.last?.output?["text"] == "A red square.")
        #expect(await recorder.values.count == 2)
    }

    @Test(arguments: [false, true])
    func unscopesPromptWarningsAndRetainsStableCode(_ streaming: Bool) async throws {
        let global = TextWarningRecorder()
        let model = ReleasedTextFixture([completionText("A red square.", warnings: [providerWarning])])
        try await AIWarningLogging.withLogger(global) {
            try await run(model: model, streaming: streaming, messages: [imagePrompt])
        }
        #expect(await global.values == [
            .init(warnings: [imageWarning]),
            .init(warnings: [providerWarning], providerID: model.providerID, modelID: model.modelID)
        ])
        #expect(aiDeprecationCode(setting: try #require(imageWarning.setting)) == "AISDK_DEP_IMAGE_CONTENT_PART")
    }

    @Test(arguments: [false, true])
    func fileURLWarningsNeverContainASignedURL(_ streaming: Bool) async throws {
        let telemetry = TextWarningTelemetry()
        let recorder = TextWarningRecorder()
        let signature = "secret-signature"
        let messages: [AIMessage] = [
            .user("Read the report."),
            .assistant(toolCalls: [.init(id: "call-1", name: "report", arguments: "{}")]),
            .toolResult(.init(toolCallID: "call-1", toolName: "report", result: [
                "type": "content", "value": [["type": "file-url", "url": .string("https://files.example.com/report?signature=\(signature)")]]
            ]))
        ]
        let model = ReleasedTextFixture([completionText("Done.")])
        try await run(model: model, streaming: streaming, messages: messages,
            telemetry: .init(includesInput: false, includesOutput: false, integrations: [telemetry]),
            handler: { await recorder.logWarnings($0) })
        let events = await telemetry.events
        let end = try #require(events.last)
        #expect(end.kind == .end)
        #expect(end.warnings.map(\.setting) == ["\"tool-result\" content of type \"file-url\""])
        #expect(end.warnings[0].message?.contains("Unable to infer media type from URL.") == true)
        #expect(!String(describing: events).contains(signature))
        #expect(!String(describing: await recorder.values).contains(signature))
    }

    @Test func conversionCollectsBothLegacyTypesWithoutLogging() async throws {
        let global = TextWarningRecorder()
        let messages: [AIMessage] = [
            .init(role: .user, content: [.imageURL("data:image/png;base64,AAECAw==")]),
            .assistant(toolCalls: [.init(id: "toolCallId", name: "toolName", arguments: "{}")]),
            .toolResult(.init(toolCallID: "toolCallId", toolName: "toolName", result: [
                "type": "content", "value": [["type": "image-data", "data": "dGVzdA==", "mediaType": "image/png"]]
            ]))
        ]
        let warnings = await AIWarningLogging.withLogger(global) { languageModelPromptWarnings(messages) }
        #expect(warnings.map(\.setting) == ["\"image\" content part", "\"tool-result\" content of type \"image-data\""])
        #expect(await global.values.isEmpty)
    }

    @Test(arguments: [true, false])
    func prependsPromptWarningWithOrWithoutProviderStreamStart(_ providerEmitsStart: Bool) async throws {
        let recorder = TextWarningRecorder()
        let providerWarning = providerWarning
        var request = LanguageModelRequest(messages: [imagePrompt])
        request.experimentalDownload = { _ in [.init(data: Data([1, 2, 3]), mediaType: "image/png")] }
        let model = SteeringFixtureModel(stream: { _, continuation in
            if providerEmitsStart { continuation.yield(.streamStart(warnings: [providerWarning])) }
            continuation.yield(.textStart(id: "1"))
            continuation.yield(.textDeltaPart(id: "1", delta: "hello"))
            continuation.yield(.textEnd(id: "1"))
            continuation.yield(.finishMetadata(reason: "stop", usage: steeringUsage(10)))
        })
        let stream = AI.streamText(model: model, request: request, retryPolicy: .none,
            onWarning: { await recorder.logWarnings($0) })
        var starts: [[AIWarning]] = []
        for try await part in stream { if case let .streamStart(warnings) = part { starts.append(warnings) } }
        #expect(starts == [providerEmitsStart ? [imageWarning, providerWarning] : [imageWarning]])
        #expect(await recorder.values.first == .init(warnings: [imageWarning]))
    }

    @Test func retriesSetupWithoutRepeatingItsPromptWarningsAndKeepsStepStart() async throws {
        let recorder = TextWarningRecorder()
        let calls = SteeringTestTrace()
        let model = SteeringFixtureModel(stream: { request, continuation in
            if await calls.begin(request) == 1 {
                throw AIError.apiCall(.init(provider: "mock-provider", url: "https://api.example.com",
                    requestBody: [:], statusCode: 503, responseHeaders: ["retry-after-ms": "1"], responseBody: "Service Unavailable"))
            }
            for part in steeringTextParts("A red square.") { continuation.yield(part) }
        })
        var request = LanguageModelRequest(messages: [imagePrompt])
        request.experimentalDownload = { _ in [.init(data: Data([1, 2, 3]), mediaType: "image/png")] }
        let result = AI.streamText(model: model, request: request, retryPolicy: .init(maxRetries: 1, initialDelayNanoseconds: 0),
            onWarning: { event in
                await recorder.logWarnings(event)
                throw WarningFixtureFailure.callback
            })
        var starts: [[AIWarning]] = []
        for try await part in result { if case let .streamStart(warnings) = part { starts.append(warnings) } }
        #expect(await calls.requests.count == 2)
        #expect(await recorder.values == [.init(warnings: [imageWarning])])
        #expect(starts == [[imageWarning]])
    }

    @Test(arguments: [false, true])
    func forwardsDefaultAgentStopWarning(_ streaming: Bool) async throws {
        let model = ReleasedTextFixture(Array(repeating: completionToolCall(), count: 21))
        let global = TextWarningRecorder()
        let callback = TextWarningRecorder()
        var agent = AIToolLoopAgent(model: model, executableTools: [steeringWeatherTool { _ in "sunny" }], retryPolicy: .none)
        agent.onWarning = { await callback.logWarnings($0) }
        try await AIWarningLogging.withLogger(global) {
            if streaming { for try await _ in agent.stream(prompt: steeringQuestion) {} }
            else { _ = try await agent.generate(prompt: steeringQuestion) }
        }
        let observed = await callback.values
        #expect(observed.count == 1)
        #expect(observed.first?.warnings.first?.message?.contains("isStepCount(20)") == true)
        #expect(observed.first?.providerID == model.providerID)
        #expect(observed.first?.modelID == model.modelID)
        #expect(await global.values.isEmpty)
    }

    private func run(model: ReleasedTextFixture, streaming: Bool, tools: [AITool] = [],
        messages: [AIMessage] = [.user(steeringQuestion)], telemetry: Telemetry.Options? = nil,
        handler: AICallback<AIWarningLogEvent>? = nil) async throws {
        let request = LanguageModelRequest(messages: messages)
        if streaming {
            let result = AI.streamTextResult(model: model, request: request, executableTools: tools,
                stopWhen: [.isStepCount(5)], retryPolicy: .none, telemetry: telemetry, onWarning: handler)
            for try await _ in result.parts {}
        } else {
            _ = try await AI.generateText(model: model, request: request, executableTools: tools,
                stopWhen: [.isStepCount(5)], retryPolicy: .none, telemetry: telemetry, onWarning: handler)
        }
    }
}

private enum WarningFixtureFailure: Error { case callback }

private actor TextWarningRecorder: AIWarningLogger {
    private(set) var values: [AIWarningLogEvent] = []
    func logWarnings(_ event: AIWarningLogEvent) async { values.append(event) }
}

private actor TextWarningTelemetry: Telemetry.Integration {
    private(set) var events: [Telemetry.Event] = []
    func record(_ event: Telemetry.Event) async { events.append(event) }
}
