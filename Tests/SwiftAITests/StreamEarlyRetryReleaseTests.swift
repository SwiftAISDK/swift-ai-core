import Foundation
import SwiftAI
import Testing

// ai 7.1.5, generate-text/stream-text.test.ts.
private func busy(_ message: String = "server overloaded") -> LanguageStreamPart {
    .providerError(AIStreamProviderError(message: message, type: "server_error", code: "server_is_overloaded", statusCode: 503))
}

private func recover(_ output: SteeringFixtureModel.Continuation) {
    output.yield(.responseMetadata(.init(id: "recovered-response")))
    output.yield(.textStart(id: "1"))
    output.yield(.textDeltaPart(id: "1", delta: "recovered"))
    output.yield(.textEnd(id: "1"))
    output.yield(.finishMetadata(reason: "stop", usage: .init(inputTokens: 1, outputTokens: 1, totalTokens: 2)))
}

private func collectEarlyRetry(
    _ stream: AsyncThrowingStream<LanguageStreamPart, Error>
) async throws -> [LanguageStreamPart] {
    var parts: [LanguageStreamPart] = []
    for try await part in stream { parts.append(part) }
    return parts
}

private func textOfEarlyRetry(_ parts: [LanguageStreamPart]) -> String {
    parts.compactMap { part in
        if case .textDeltaPart(_, let text, _) = part { return text }
        return nil
    }.joined()
}

@Test(arguments: ["metadata", "ping", "raw", "typed", "default"])
func streamEarlyRetryUsesModelBudgetBeforeOutput(_ observation: String) async throws {
    let trace = SteeringTestTrace()
    let model = SteeringFixtureModel(stream: { request, output in
        let attempt = await trace.begin(request)
        output.yield(.streamStart(warnings: []))
        output.yield(.responseMetadata(.init(id: "attempt-\(attempt)", headers: ["retry-after-ms": "0"])))
        if observation == "raw" { output.yield(.raw(["attempt": .number(Double(attempt))])) }
        if observation == "ping" { output.yield(.ping) }
        if attempt == 1 {
            if observation == "typed" {
                throw AIAPICallError(provider: "test", statusCode: 503, responseBody: "overloaded")
            }
            output.yield(busy())
        } else {
            recover(output)
        }
    })
    let parts = try await collectEarlyRetry(AI.streamText(
        model: model, request: .init(messages: [.user("test-input")], includeRawChunks: observation == "raw"),
        retryPolicy: observation == "default" ? .default : .init(maxRetries: 2, initialDelayNanoseconds: 0),
        onError: { await trace.error($0) }
    ))
    #expect(await trace.requests.count == 2)
    #expect(await trace.errors.isEmpty)
    #expect(textOfEarlyRetry(parts) == "recovered")
    #expect(parts.allSatisfy { $0.streamProviderError == nil })
    #expect(parts.contains(.responseMetadata(.init(id: "recovered-response"))))
    if observation == "raw" {
        #expect(parts.compactMap { if case .raw(let value) = $0 { value } else { nil } } == [JSONValue.object(["attempt": 1]), JSONValue.object(["attempt": 2])])
    }
}

@Test(arguments: ["none", "text-start", "text-delta", "reasoning-delta", "tool-input-start", "source", "file", "custom"])
func streamEarlyRetryStopsAfterAnyOutputOrDisabledBudget(_ kind: String) async throws {
    let trace = SteeringTestTrace()
    let model = SteeringFixtureModel(stream: { request, output in
        _ = await trace.begin(request)
        output.yield(.streamStart(warnings: []))
        switch kind {
        case "text-start": output.yield(.textStart(id: "part-1"))
        case "text-delta": output.yield(.textDeltaPart(id: "part-1", delta: "partial"))
        case "reasoning-delta": output.yield(.reasoningDeltaPart(id: "r1", delta: "x"))
        case "tool-input-start": output.yield(.toolInputStart(id: "call-1", name: "tool1"))
        case "source": output.yield(.source(.init(id: "s1", sourceType: "url", url: "https://example.test", title: "example")))
        case "file": output.yield(.file(.init(mediaType: "text/plain", data: Data([1]))))
        case "custom": output.yield(.custom(["kind": "test.kind"]))
        default: break
        }
        output.yield(busy())
    })
    let parts = try await collectEarlyRetry(AI.streamText(
        model: model, request: .init(messages: [.user("test-input")]),
        retryPolicy: .init(maxRetries: kind == "none" ? 0 : 2, initialDelayNanoseconds: 0),
        onError: { await trace.error($0) }
    ))
    #expect(await trace.requests.count == 1)
    #expect(await trace.errors.count == 1)
    #expect(parts.compactMap(\.streamProviderError).map(\.message) == ["server overloaded"])
}

@Test(arguments: ["final-stream", "final-request", "all-request", "headers", "explicit", "callback", "default-delay"])
func streamEarlyRetrySharesBudgetAndContinuesSchedule(_ scenario: String) async throws {
    let trace = SteeringTestTrace()
    let requestError = AIAPICallError(
        provider: "test", statusCode: 503,
        responseHeaders: scenario == "default-delay" ? [:] : ["retry-after-ms": "0"],
        responseBody: "transient request error"
    )
    let model = SteeringFixtureModel(stream: { request, output in
        let index = await trace.begin(request)
        switch (scenario, index) {
        case ("all-request", _), ("final-stream", 1), ("final-request", 1), ("final-request", 3),
             ("explicit", 1), ("explicit", 3), ("callback", 1), ("callback", 3), ("default-delay", 2):
            throw requestError
        case ("final-stream", 2), ("final-request", 2), ("headers", 1), ("default-delay", 1):
            let headers = scenario == "headers" ? ["retry-after-ms": "4"] : scenario == "default-delay" ? [:] : ["retry-after-ms": "0"]
            output.yield(.responseMetadata(.init(headers: headers)))
            output.yield(busy("first overload"))
        case ("final-stream", 3):
            output.yield(busy("final overload"))
        case ("explicit", 2), ("callback", 2):
            output.yield(.responseMetadata(.init(headers: ["retry-after-ms": "0"])))
            output.yield(.textStart(id: "attempt-first"))
            output.yield(.textDeltaPart(id: "attempt-first", delta: "partial"))
            output.yield(.providerError(.init(message: "mid-stream failure", statusCode: 503)))
        default:
            recover(output)
        }
    })

    let stream = AI.streamText(
        model: model, request: .init(messages: [.user("test-input")]),
        retryPolicy: .init(maxRetries: scenario == "explicit" || scenario == "callback" ? 1 : 2, initialDelayNanoseconds: 10_000_000),
        streamRetries: scenario == "explicit" ? 1 : nil,
        telemetry: .init(integrations: [trace]),
        onError: { error in
            await trace.error(error)
            if scenario == "callback", error.error is AIStreamProviderError { error.requestRetry() }
        }
    )
    switch scenario {
    case "all-request", "final-request":
        do {
            _ = try await collectEarlyRetry(stream)
            Issue.record("Expected unsuccessful request")
        } catch let error as AIRetryError {
            #expect(scenario == "all-request")
            #expect(error.reason == .maxRetriesExceeded && error.attempts == 3 && error.errors.count == 3)
        } catch let error as AIAPICallError {
            #expect(scenario == "final-request")
            #expect(error == requestError)
        }
        #expect(await trace.requests.count == 3)
        #expect(await trace.errors.count == 1)
    case "final-stream":
        let parts = try await collectEarlyRetry(stream)
        #expect(await trace.requests.count == 3)
        #expect(await trace.errors.count == 1)
        #expect(parts.compactMap(\.streamProviderError).map(\.message) == ["final overload"])
    case "explicit", "callback":
        let parts = try await collectEarlyRetry(stream)
        #expect(await trace.requests.count == 4)
        #expect(await trace.errors.count == 1)
        #expect(parts.compactMap(\.streamProviderError).isEmpty)
        #expect(textOfEarlyRetry(parts) == "partialrecovered")
    default:
        let parts = try await collectEarlyRetry(stream)
        #expect(textOfEarlyRetry(parts) == "recovered")
        #expect(await trace.requests.count == (scenario == "headers" ? 2 : 3))
        let retries = await trace.events.filter { $0.kind == .retry }
        #expect(retries.compactMap(\.delayNanoseconds) == (scenario == "headers" ? [4_000_000] : [10_000_000, 20_000_000]))
        #expect(await trace.errors.isEmpty)
    }
}

@Test func streamEarlyRetryAbortsPendingDelay() async throws {
    let trace = SteeringTestTrace()
    let abort = AIAbortController()
    let model = SteeringFixtureModel(stream: { request, output in
        _ = await trace.begin(request)
        output.yield(.streamStart(warnings: []))
        output.yield(.responseMetadata(.init(headers: ["retry-after-ms": "10000"])))
        output.yield(busy())
    })
    let stream = AI.streamText(
        model: model, request: .init(messages: [.user("test-input")], abortSignal: abort.signal),
        telemetry: .init(integrations: [trace]), onError: { await trace.error($0) },
        onAbort: { await trace.abort($0) }
    )
    let consumer = Task { try await collectEarlyRetry(stream) }
    for _ in 0..<500 {
        if await trace.events.contains(where: { $0.kind == .retry }) { break }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    #expect(await trace.events.contains { $0.kind == .retry })
    abort.abort(reason: "stop retry")
    #expect(try await consumer.value.allSatisfy { $0.streamProviderError == nil })
    #expect(await trace.requests.count == 1)
    #expect(await trace.errors.isEmpty)
    #expect(await trace.aborts.map(\.reason) == ["stop retry"])
}
