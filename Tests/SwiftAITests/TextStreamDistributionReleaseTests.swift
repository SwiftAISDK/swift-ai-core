import Foundation
import Testing
import SwiftAIProvider
@testable import SwiftAI

private actor ProjectionTrace {
    var chunks: [LanguageStreamPart] = []
    var failures = 0
    func record(_ part: LanguageStreamPart) { chunks.append(part) }
    func failed() { failures += 1 }
}

private func readAllParts(_ stream: TextPartSequence) async throws -> [LanguageStreamPart] {
    var parts: [LanguageStreamPart] = []
    for try await part in stream { parts.append(part) }
    return parts
}

@Suite(.timeLimit(.minutes(1))) struct TextStreamDistributionReleaseTests {
    @Test func readersShareConsumptionAndCallbacks() async throws {
        let model = ReleasedTextFixture([completionText("Hello")])
        let trace = ProjectionTrace()
        let result = AI.streamTextResult(model: model, request: .init(messages: [.user("hello")]), onChunk: {
            await Task.yield()
            await trace.record($0)
            throw SteeringFixtureError.providerFailure
        })
        async let first = readAllParts(result.parts)
        async let text = result.text
        async let end = result.completion
        for try await _ in result.parts { break }
        let second = try await readAllParts(result.parts)
        let values = try await (first, text, end)
        #expect(!second.isEmpty)
        #expect(values.0 == second)
        #expect(values.1 == "Hello")
        #expect(values.2.finishReason == "stop")
        #expect(try await result.text == "Hello")
        #expect(try await readAllParts(result.parts) == second)
        #expect(await trace.chunks == second)
        #expect(await model.trace.requests.count == 1)
    }

    @Test func failureReachesAllGetters() async throws {
        let trace = ProjectionTrace()
        let model = ReleasedTextFixture([])
        let result = AI.streamTextResult(model: model, request: .init(messages: [.user("test")]), retryPolicy: .none)
        await #expect(throws: AIError.self) { try await result.consumeStream { _ in await trace.failed() } }
        await #expect(throws: AIError.self) { try await result.completion }
        await #expect(throws: AIError.self) { try await result.stoppedBy }
        await #expect(throws: AIError.self) { try await result.text }
        await #expect(throws: AIError.self) { try await readAllParts(result.parts) }
        #expect(await trace.failures == 1)
        #expect(await model.trace.requests.count == 1)
    }

    @Test func minimalReaderAndCompletionAreIndependent() async throws {
        let model = ReleasedTextFixture([completionText("once")])
        let trace = ProjectionTrace()
        let result = AI.streamTextResult(model: model, request: .init(messages: [.user("test")]),
                                         retention: .minimal, onChunk: { await trace.record($0) })
        async let early = result.completion
        let first = result.parts
        await #expect(throws: AITextStreamReadError.alreadyConsumed) { try await result.consumeStream() }
        await #expect(throws: AITextStreamReadError.unavailableWithMinimalRetention) { try await result.text }
        let parts = try await readAllParts(first)
        let end = try await early
        #expect(parts == (await trace.chunks))
        #expect(end.finishReason == "stop")
        #expect(try await result.completion == end)
        #expect(await model.trace.requests.count == 1)
    }

    @Test func minimalEarlyBreakCancels() async throws {
        let result = AI.streamTextResult(model: ReleasedTextFixture([completionText("first")]),
            request: .init(messages: [.user("test")]), retention: .minimal)
        for try await _ in result.parts { break }
        await #expect(throws: CancellationError.self) { try await result.completion }
    }

    @Test func minimalProducerWaitsForEachRead() async throws {
        let hub = TextStreamDistribution(retention: .minimal)
        let attempted = AIAbortController()
        let delivered = AIAbortController()
        let sender = Task {
            attempted.abort()
            try await hub.publish(.textDelta("hello"))
            delivered.abort()
            await hub.finish(.success(()))
        }
        _ = await attempted.signal.waitUntilAborted()
        await Task.yield()
        #expect(!delivered.signal.isAborted)
        #expect(try await readAllParts(hub.stream()) == [.textDelta("hello")])
        try await sender.value
        #expect(delivered.signal.isAborted)
    }

    @Test(arguments: [true, false]) func resetArrayParser(_ retry: Bool) async throws {
        let output = Output.array(element: JSONValue.object(["type": "integer"]), as: Int.self)
        let parts = TextPartSequence { continuation in
            continuation.yield(.textDelta(#"{"elements":[1,2]}"#))
            if retry { continuation.yield(.resetStep) }
            else {
                continuation.yield(.toolCall(steeringWeatherCall))
                continuation.yield(.finish(reason: "tool-calls", usage: nil))
            }
            for ch in #"{"elements":[3,4]}"# { continuation.yield(.textDelta(String(ch))) }
            continuation.yield(.finish(reason: "stop", usage: nil))
            continuation.finish()
        }
        var snapshots: [[Int]] = []
        for try await part in mapStructuredLanguageStreamToOutputStream(parts, output: output, providerID: "test", repairText: nil) {
            if case .partialOutput(let values) = part { snapshots.append(values) }
        }
        #expect(snapshots == [[1, 2], [], [3], [3, 4]])
        var edited = snapshots
        edited[0].append(9)
        #expect(snapshots[0] == [1, 2])
    }
}
