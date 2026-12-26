import Foundation
import Testing
import SwiftAIProvider
import SwiftAIProviderUtilities
@testable import SwiftAI

@Suite struct CoreReleaseContractsTests {
    private func parts(_ events: [LanguageStreamPart]) -> AsyncThrowingStream<LanguageStreamPart, Error> {
        AsyncThrowingStream { continuation in
            for part in events { continuation.yield(part) }
            continuation.finish()
        }
    }

    @Test(arguments: ["search", "code", "successful", "denied", "mismatched", "incomplete", "failed"])
    func discoveryFromHistory(_ scenario: String) async throws {
        let state = AIToolDiscoveryState()
        let weather = AITool(name: "getWeather", parameters: ["type": "object"], deferLoading: true) { _ in "sunny" }
        let name = ["search", "mismatched"].contains(scenario) ? "search" : scenario == "code" ? "code" : "getWeather"
        let call = AIToolCall(id: "w", name: name, arguments: "{}")
        let output: JSONValue = switch scenario {
        case "search", "code": ["type": "json", "value": ["tools": [["name": "getWeather"]]]]
        case "denied": ["type": "execution-denied"]
        case "failed": ["type": "error-text", "value": "not loaded"]
        default: ["type": "text", "value": "sunny"]
        }
        var messages = [AIMessage(role: .assistant, content: [.toolCall(call)])]
        if scenario != "incomplete" {
            messages.append(.init(role: .tool, content: [.toolResult(.init(toolCallID: "w",
                toolName: scenario == "mismatched" ? "getWeather" : name, result: output))]))
        }
        let tools = [toolSearch(name: "search"), weather]
        let loaded = try await state.prepare(tools: tools, routing: [:], messages: messages)
        let next = try await state.prepare(tools: tools, routing: [:])
        let expected = ["search", "successful"].contains(scenario) ? ["search", "getWeather"] : ["search"]
        #expect(loaded.modelTools.map(\.name) == expected)
        #expect(next.modelTools.map(\.name) == expected)
    }

    @Test func middlewareDefaultsAndRepeatedDelimiters() async throws {
        for value in [nil, "low", "provider-default"] {
            var request = LanguageModelRequest(messages: [.user("test")])
            request.reasoning = value
            #expect(applyingDefaultSettings(.init(reasoning: "high"), to: request).reasoning == (value ?? "high"))
        }
        let input = "[[think]]plan[[/think]]answer".map { LanguageStreamPart.textDelta(String($0)) }
        var text = "", reasoning = ""
        for try await event in extractReasoningStream(parts(input), opening: "[[think]]", closing: "[[/think]]",
                                                     separator: "\n", startWithReasoning: false) {
            if case .textDeltaPart(_, let delta, _) = event { text += delta }
            if case .reasoningDeltaPart(_, let delta, _) = event { reasoning += delta }
        }
        #expect(text == "answer")
        #expect(reasoning == "plan")
    }

    @Test func retryText() async throws {
        let cases: [(String, [String], [String])] = [
            ("Kept", ["Ke","pt"], []), ("Failed attempt", ["OK"], ["OK"]), ("Failed", ["F","ine"], ["F","ine"]),
            ("Fail", ["Pass"], ["Pass"]), ("Failed", ["Fail"], ["Fail"]), ("🎯", ["🎯","!"], ["!"])
        ]
        for (first, retry, expected) in cases {
            var input: [LanguageStreamPart] = [.textStart(id: "0"), .textDeltaPart(id: "0", delta: first),
                .textEnd(id: "0"), .textStart(id: "cut"), .textDeltaPart(id: "cut", delta: "Cut off"), .resetStep, .textStart(id: "0")]
            input += retry.map { .textDeltaPart(id: "0", delta: $0) }
            input += [.textEnd(id: "0"), .textStart(id: "retry"), .textDeltaPart(id: "retry", delta: " Retried"), .textEnd(id: "retry")]
            var values: [String] = []
            for try await value in toTextStream(parts(input)) { values.append(value) }
            #expect(values == [first, "Cut off"] + expected + [" Retried"])
        }
    }

    @Test func contentSnapshotsAndOrphanCitations() {
        let citation = AICitation(source: .init(id: "cited", sourceType: "url", url: "https://example.com/cited",
                                                title: "Cited reference"), startIndex: 0, endIndex: 5)
        var step = LanguageStreamToolStep()
        step.record(.textEndWithCitations(id: "t", citations: [citation]))
        #expect(step.orderedContent == [.text("", citations: [citation])])
        step.record(.resetStep)
        step.record(.textStart(id: "t", providerMetadata: ["a": true]))
        step.record(.textDeltaPart(id: "t", delta: "Hello", providerMetadata: ["b": true]))
        step.record(.textEndWithCitations(id: "t", citations: [citation], providerMetadata: ["c": true]))
        step.record(.toolResult(.init(toolCallID: "a", toolName: "tool", result: 3, preliminary: true)))
        let previous = step.orderedContent
        step.record(.resetStep)
        step.record(.textDelta("next"))
        #expect(previous == [.text("Hello", citations: [citation], providerMetadata: ["a": true, "b": true, "c": true])])
        #expect(step.orderedContent == [.text("next")])
    }
}

extension CoreReleaseContractsTests {
    @Test(arguments: [true, false]) func strictLifecycle(_ collect: Bool) throws {
        var accumulator = AIStreamContentAccumulator(collectContent: collect, includePreliminaryToolResults: true)
        for part in [LanguageStreamPart.textDeltaPart(id: "missing", delta: "hi"), .textEnd(id: "missing"),
                     .reasoningDeltaPart(id: "missing", delta: "hmm"), .reasoningEnd(id: "missing")] {
            #expect(throws: AIError.self) { try accumulator.consume(part) }
        }
        try accumulator.consume(.textStart(id: "t"))
        try accumulator.consume(.textDeltaPart(id: "t", delta: "hello"))
        try accumulator.consume(.textEnd(id: "t"))
        #expect(throws: AIError.self) { try accumulator.consume(.textDeltaPart(id: "t", delta: "after")) }
        let result = AIToolResult(toolCallID: "a", toolName: "search", result: ["status": "loading"], preliminary: true)
        try accumulator.consume(.toolResult(result))
        #expect(accumulator.content == (collect ? [.text("hello"), .toolResult(result)] : []))
        try accumulator.consume(.resetStep)
        #expect(accumulator.content.isEmpty)
    }

    @Test(arguments: [true, false]) func citationEndAndDispatcher(_ enabled: Bool) async throws {
        let trace = SteeringTestTrace()
        let citation = AICitation(source: .init(id: "cited", sourceType: "url", url: "https://example.com/cited",
                                                title: "Cited reference"), startIndex: 0, endIndex: 5)
        let model = SteeringFixtureModel(stream: { _, output in
            output.yield(.textStart(id: "t"))
            output.yield(.textDeltaPart(id: "t", delta: "Hello"))
            output.yield(.textEndWithCitations(id: "t", citations: [citation]))
            output.yield(.finish(reason: "stop", usage: nil))
        })
        let options = Telemetry.Options(isEnabled: enabled, integrations: [trace])
        let result = AI.streamTextResult(model: model, request: .init(messages: [.user("test")]), telemetry: options)
        #expect(try await result.text == "Hello")
        #expect(try await result.completion.citations == [citation])
        let events = await trace.events
        if enabled {
            let end = try #require(events.last(where: { $0.kind == .end }))
            #expect(end.output?["citations"]?[0]?["source"]?["id"] == "cited")
            #expect(end.output?["citations"]?[0]?["endIndex"] == 5)
        } else { #expect(events.isEmpty) }
        let dispatcher = TelemetryDispatcher(options: options)
        let answer = try await dispatcher.executeTool(callID: "call", toolCallID: "t", toolName: "search") { 42 }
        #expect(answer == 42)
    }
}
