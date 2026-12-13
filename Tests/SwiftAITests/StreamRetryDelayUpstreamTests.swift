import Foundation
import Testing
import SwiftAIProvider
import SwiftAIProviderUtilities
@testable import SwiftAI

// ai@7.1.1, generate-text/stream-text-retry-delay.test.ts.
@Suite struct StreamRetryDelayUpstreamTests {
    @Test func waitsForExponentialBackoffBetweenAttempts() async throws {
        let trace = SteeringTestTrace()
        let model = recovering(trace, failures: 2)
        let stream = AI.streamText(model: model, request: .init(messages: [.user("test")]),
                                   retryPolicy: .init(maxRetries: 0), streamRetries: 3, telemetry: .init(integrations: [trace]))
        #expect(try await text(stream) == "hello")
        #expect(await trace.requests.count == 3)
        let delays = await trace.events.filter { $0.kind == .retry }.compactMap(\.delayNanoseconds)
        #expect(delays == [2_000_000_000, 4_000_000_000])
    }

    @Test func prefersErrorHeadersOverStreamHeaders() async throws {
        let trace = SteeringTestTrace()
        let model = recovering(trace, responseHeaders: ["retry-after": "1"], errorHeaders: ["Retry-After-Ms": "125"])
        let stream = AI.streamText(model: model, request: .init(messages: [.user("test")]),
                                   retryPolicy: .init(maxRetries: 0), streamRetries: 1, telemetry: .init(integrations: [trace]))
        #expect(try await text(stream) == "hello")
        #expect(await trace.events.filter { $0.kind == .retry }.compactMap(\.delayNanoseconds) == [125_000_000])
        #expect(await trace.requests.count == 2)
    }

    @Test func runsCallbackBeforeSchedulingTheRequestedRetry() async throws {
        let trace = SteeringTestTrace()
        let model = recovering(trace)
        let stream = AI.streamText(model: model, request: .init(messages: [.user("test")]),
                                   retryPolicy: .init(maxRetries: 0), streamRetries: 0, telemetry: .init(integrations: [trace]),
                                   onError: { event in
            await trace.error(event)
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect(await trace.requests.count == 1)
            event.requestRetry()
        })
        #expect(try await text(stream) == "hello")
        #expect(await trace.requests.count == 2)
        #expect(await trace.errors.count == 1)
        #expect(await trace.events.filter { $0.kind == .retry }.compactMap(\.delayNanoseconds) == [2_000_000_000])
    }

    @Test func abortDuringBackoffDoesNotRetry() async throws {
        let trace = SteeringTestTrace()
        let abort = AIAbortController()
        let model = recovering(trace)
        let result = Task {
            let stream = AI.streamText(
                model: model, request: .init(messages: [.user("test")], abortSignal: abort.signal),
                retryPolicy: .init(maxRetries: 0), streamRetries: 1, telemetry: .init(integrations: [trace]),
                onAbort: { await trace.abort($0) }
            )
            for try await _ in stream {}
        }
        for _ in 0..<1000 {
            if await trace.events.contains(where: { $0.kind == .retry }) { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(await trace.events.contains { $0.kind == .retry })
        abort.abort(reason: "test abort")
        try await result.value
        #expect(await trace.aborts.map(\.reason) == ["test abort"])
        #expect(await trace.requests.count == 1)
    }

    @Test func cancellingTheReaderDuringBackoffDoesNotRetry() async throws {
        let trace = SteeringTestTrace()
        let model = recovering(trace)
        let consuming = Task {
            let stream = AI.streamText(model: model, request: .init(messages: [.user("test")]),
                                       retryPolicy: .init(maxRetries: 0), streamRetries: 1, telemetry: .init(integrations: [trace]))
            for try await _ in stream {}
        }
        defer { consuming.cancel() }
        try await waitForEvent(.retry, in: trace)
        consuming.cancel()
        try await consuming.value
        try await waitForEvent(.abort, in: trace)
        #expect(await trace.requests.count == 1)
    }

    @Test func handlesPublishedRetryHeaderCases() {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        let fallback: UInt64 = 2_000_000_000
        let cases: [([String: String], UInt64)] = [
            (["retry-after": "1"], 1_000_000_000),
            (["retry-after-ms": "125"], 125_000_000),
            (["Retry-After": "1"], 1_000_000_000),
            (["retry-after": "Thu, 01 Jan 2026 00:00:01 GMT"], 1_000_000_000),
            (["Retry-After-Ms": "125", "retry-after": "1"], 125_000_000),
            (["retry-after": "invalid"], fallback),
            (["retry-after-ms": "-1"], fallback),
            (["retry-after": "60"], fallback)
        ]
        for (headers, expected) in cases {
            #expect((retryHeaderDelayNanoseconds(from: headers, exponentialBackoffDelay: fallback, now: now) ?? fallback) == expected)
        }
    }

    private func recovering(
        _ trace: SteeringTestTrace, failures: Int = 1,
        responseHeaders: [String: String] = [:], errorHeaders: [String: String]? = nil
    ) -> SteeringFixtureModel {
        SteeringFixtureModel(stream: { request, stream in
            if await trace.begin(request) <= failures {
                stream.yield(.responseMetadata(.init(headers: responseHeaders)))
                var error = AIStreamProviderError(message: "overloaded", statusCode: 503)
                error.responseHeaders = errorHeaders
                stream.yield(.providerError(error))
            } else {
                for part in steeringTextParts("hello") { stream.yield(part) }
            }
        })
    }

    private func text(_ stream: AsyncThrowingStream<LanguageStreamPart, Error>) async throws -> String {
        var output = ""
        for try await part in stream {
            if case let .textDeltaPart(_, delta, _) = part { output += delta }
            if case let .textDelta(delta) = part { output += delta }
        }
        return output
    }

    private func waitForEvent(_ kind: Telemetry.Event.Kind, in trace: SteeringTestTrace) async throws {
        for _ in 0..<200 {
            if await trace.events.contains(where: { $0.kind == kind }) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Missing \(kind) telemetry")
    }
}
