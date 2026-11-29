import Foundation
import SwiftAI
import SwiftAIProvider
import Testing

// ai@7.0.184, middleware/extract-reasoning-middleware.test.ts and middleware/simulate-streaming-middleware.test.ts.
@Suite struct TextCompletionMiddlewareUpstreamTests {
    @Test(arguments: ReasoningFixture.all)
    func extractsReasoningAndReportsModelCompletion(_ fixture: ReasoningFixture) async throws {
        let model = SteeringFixtureModel(stream: { _, continuation in
            continuation.yield(.responseMetadata(.init(id: "id-0", timestamp: Date(timeIntervalSince1970: 0), modelID: "mock-model-id")))
            continuation.yield(.textStart(id: "1"))
            for delta in fixture.deltas { continuation.yield(.textDeltaPart(id: "1", delta: delta)) }
            continuation.yield(.textEnd(id: "1"))
            continuation.yield(.finishMetadata(reason: "stop", usage: reasoningUsage))
        })
        let wrapped = wrapLanguageModel(model,
            middleware: extractReasoningMiddleware(tagName: "think", startWithReasoning: fixture.prepend))
        let result = AI.streamTextResult(model: wrapped, request: .init(messages: [.user("Hello, how can I help?")]),
            retryPolicy: .none)
        var parts: [LanguageStreamPart] = []
        for try await part in result.parts { parts.append(part) }
        #expect(textFrom(parts) == fixture.text)
        #expect(reasoningFrom(parts) == fixture.reasoning)
        #expect(parts.contains(.responseMetadata(.init(id: "id-0", timestamp: Date(timeIntervalSince1970: 0), modelID: "mock-model-id"))))
        #expect(parts.last == .finishMetadata(reason: "stop", usage: reasoningUsage))
        let end = try await result.completion
        #expect(end.stoppedBy == .model)
        #expect(end.finishReason == "stop")
        #expect(end.usage == reasoningUsage)
    }

    @Test(arguments: SimulatedFixture.all)
    func simulatesTheReleasedContentAndExit(_ fixture: SimulatedFixture) async throws {
        let model = ReleasedTextFixture([.init(
            text: "", content: fixture.content, finishReason: fixture.reason, usage: reasoningUsage,
            providerMetadata: fixture.metadata, rawValue: [:]
        )])
        let wrapped = wrapLanguageModel(model, middleware: simulateStreamingMiddleware())
        let request = LanguageModelRequest(messages: [.user("Test prompt")],
            tools: Dictionary(uniqueKeysWithValues: fixture.calls.map { ($0.name, ["type": "object"] as JSONValue) }))
        let result = AI.streamTextResult(model: wrapped, request: request, retryPolicy: .none)
        var parts: [LanguageStreamPart] = []
        for try await part in result.parts { parts.append(part) }
        #expect(textFrom(parts) == "This is a test response")
        #expect(reasoningFrom(parts) == fixture.content.compactMap { part in
            if case let .reasoning(text, _) = part { text } else { nil }
        }.joined())
        let expectedReasoningMetadata = fixture.content.compactMap { part -> [String: JSONValue]? in
            if case let .reasoning(_, metadata) = part { return metadata }
            return nil
        }
        #expect(parts.compactMap { part -> [String: JSONValue]? in
            if case let .reasoningStart(_, metadata) = part { return metadata }
            return nil
        } == expectedReasoningMetadata)
        #expect(parts.compactMap { if case let .toolCall(call) = $0 { call } else { nil } } == fixture.calls)
        #expect(parts.last == .finishMetadata(reason: fixture.reason, usage: reasoningUsage, providerMetadata: fixture.metadata))
        let end = try await result.completion
        #expect(end.stoppedBy == (fixture.calls.isEmpty ? .model : .toolWithoutExecute))
        #expect(end.finishReason == fixture.reason)
        #expect(end.usage == reasoningUsage)
    }
}

private let reasoningUsage = TokenUsage(inputTokens: 5, outputTokens: 10, totalTokens: 15,
    inputTokensNoCache: 5, inputTokensCacheRead: 0, inputTokensCacheWrite: 0, outputTextTokens: 10, outputReasoningTokens: 3)

struct ReasoningFixture: Sendable {
    let deltas: [String]
    let text: String
    let reasoning: String
    var prepend = false

    static let all: [Self] = [
        .init(deltas: ["<think>", "ana", "lyzing the request", "</think>", "Here", " is the response"],
            text: "Here is the response", reasoning: "analyzing the request"),
        .init(deltas: ["<think>analyzing the request</think>Here is the response<think>thinking about the response</think>more"],
            text: "Here is the response\nmore", reasoning: "analyzing the request\nthinking about the response"),
        .init(deltas: ["<think>", "ana", "lyzing the request\n", "</think>"], text: "", reasoning: "analyzing the request\n"),
        .init(deltas: ["ana", "lyzing the request\n", "</think>", "this is the response"],
            text: "this is the response", reasoning: "analyzing the request\n", prepend: true),
        .init(deltas: ["ana", "lyzing the request\n", "</think>", "this is the response"],
            text: "analyzing the request\n</think>this is the response", reasoning: ""),
        .init(deltas: ["this is the response"], text: "this is the response", reasoning: "")
    ]
}

struct SimulatedFixture: Sendable {
    let content: [AIResultContentPart]
    let reason: String
    var calls: [AIToolCall] = []
    var metadata: [String: JSONValue] = [:]

    static let all: [Self] = {
        let text: AIResultContentPart = .text("This is a test response")
        let calls: [AIToolCall] = [
            .init(id: "tool-1", name: "calculator", arguments: #"{"expression": "2+2"}"#),
            .init(id: "tool-2", name: "weather", arguments: #"{"location": "New York"}"#)
        ]
        return [
            .init(content: [text], reason: "stop"),
            .init(content: [.reasoning("This is the reasoning process"), text], reason: "stop"),
            .init(content: [text, .reasoning("First reasoning step"), .reasoning("Second reasoning step"),
                .reasoning("", providerMetadata: ["testProvider": ["signature": "abc"]])], reason: "stop"),
            .init(content: [.reasoning("First reasoning step"), .reasoning("data", providerMetadata: [
                "testProvider": ["isRedacted": true]
            ]), text], reason: "stop"),
            .init(content: [text] + calls.map(AIResultContentPart.toolCall), reason: "tool-calls", calls: calls),
            .init(content: [text], reason: "stop", metadata: ["custom": ["key": "value"]])
        ]
    }()
}

private func textFrom(_ parts: [LanguageStreamPart]) -> String {
    parts.compactMap { part -> String? in
        if case let .textDeltaPart(_, delta, _) = part { return delta }
        if case let .textDelta(delta) = part { return delta }
        return nil
    }.joined()
}

private func reasoningFrom(_ parts: [LanguageStreamPart]) -> String {
    parts.compactMap { part -> String? in
        if case let .reasoningDeltaPart(_, delta, _) = part { return delta }
        if case let .reasoningDelta(delta) = part { return delta }
        return nil
    }.joined()
}
