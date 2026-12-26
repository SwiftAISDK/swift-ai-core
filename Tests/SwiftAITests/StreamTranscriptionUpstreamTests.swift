import Foundation
import Testing
import SwiftAI
import SwiftAIProvider
import SwiftAIProviderUtilities

// ai@7.1.1 transcribe/stream-transcribe.test.ts.
@Suite struct StreamTranscriptionUpstreamTests {
    private let format = AIStreamingAudioFormat(mediaType: "audio/pcm", sampleRate: 24_000)
    private let metadata = AIResponseMetadata(timestamp: Date(timeIntervalSince1970: 1), modelID: "test-model-id", headers: ["x-test": "value"])
    private let warnings = [AIWarning(type: "other", message: "test warning")]
    private let finished = StreamingTranscriptionFinish(
        text: "Hello", segments: [.init(text: "Hello", startSecond: 0, endSecond: 1)],
        language: "en", durationInSeconds: 1, providerMetadata: ["mock": ["key": "value"]]
    )

    @Test func forwardsTheRequestAndResolvesPartsAndMetadata() async throws {
        let sample = Data([1, 2, 3])
        let output: [StreamingTranscriptionPart] = [
            .transcriptDelta(id: "item-1", delta: "Hel"),
            .transcriptDelta(id: "item-1", delta: "lo"),
            .transcriptFinal(id: "item-1", text: "Hello")
        ]
        let model = TranscriptionFixture { request in
            #expect(request.inputAudioFormat == format)
            #expect(request.includeRawChunks)
            #expect(request.providerOptions == ["test": ["foo": "bar"]])
            #expect(request.headers["user-agent"] == "test ai/7.1.20")
            var audio = request.audio.makeAsyncIterator()
            let bytes = try await audio.next()
            #expect(bytes == sample)
            return fixtureStream([.streamStart(warnings: warnings)] + output + [.finish(finished)], metadata: metadata)
        }
        let result = AI.streamTranscription(model: model, request: .init(
            audio: .chunks([sample]), inputAudioFormat: format, providerOptions: ["test": ["foo": "bar"]],
            headers: ["User-Agent": "test"], includeRawChunks: true
        ))
        let stream = try result.fullStream
        #expect(throws: AIError.self) { try result.fullStream }
        var parts: [StreamingTranscriptionPart] = []
        for try await part in stream { parts.append(part) }
        #expect(parts == output)
        #expect(try await result.text == "Hello")
        #expect(try await result.segments == finished.segments)
        #expect(try await result.language == "en")
        #expect(try await result.durationInSeconds == 1)
        #expect(try await result.providerMetadata == ["mock": ["key": "value"]])
        #expect(try await result.responses == [metadata])
        #expect(try await result.warnings == warnings)
    }

    @Test func finalPropertiesDrainTheUnclaimedStream() async throws {
        let result = transcription([.streamStart(warnings: []), .transcriptDelta(id: "item-1", delta: "Hello"), .finish(finished)])
        #expect(try await result.text == "Hello")
        #expect(try await result.segments == finished.segments)
        #expect(try await result.warnings.isEmpty)
        #expect(throws: AIError.self) { try result.fullStream }
    }

    @Test(arguments: [false, true], [false, true])
    func propagatesMissingTranscriptWhileRetainingWarnings(_ receivedError: Bool, _ receivedEmptyFinish: Bool) async throws {
        var parts: [StreamingTranscriptionPart] = [.streamStart(warnings: warnings)]
        let raw: JSONValue = ["message": "provider quota exceeded"]
        if receivedError { parts.append(.error(message: "provider quota exceeded", rawValue: raw)) }
        if receivedEmptyFinish { parts.append(.finish(.init(text: ""))) }
        let result = transcription(parts)
        do {
            _ = try await result.text
            Issue.record("Expected no transcript")
        } catch let error as AINoTranscriptGeneratedError {
            #expect(error.description == "No transcript generated.")
            #expect(error.responses == [metadata])
            if receivedError {
                let cause = try #require(error.cause as? AIStreamingTranscriptionError)
                #expect(cause.message == "provider quota exceeded")
                #expect(cause.rawValue == raw)
            } else {
                #expect(error.cause == nil)
            }
        }
        #expect(try await result.warnings == warnings)
    }

    @Test func keepsReadingAfterARecoverableProviderError() async throws {
        let error = StreamingTranscriptionPart.error(message: "provider quota exceeded")
        let result = transcription([error, .finish(finished)])
        var parts: [StreamingTranscriptionPart] = []
        for try await part in try result.fullStream { parts.append(part) }
        #expect(parts == [error])
        #expect(try await result.text == "Hello")
    }

    @Test func cancelsAudioOnSetupFailureAndKeepsTheError() async throws {
        let audio = AIStreamingAudioInput.makeStream()
        let model = TranscriptionFixture { _ in throw TranscriptionFixtureError.authenticationFailed }
        let result = AI.streamTranscription(model: model, request: .init(audio: audio.input, inputAudioFormat: format))
        let stream = try result.fullStream
        await #expect(throws: TranscriptionFixtureError.authenticationFailed) {
            for try await _ in stream {}
        }
        await #expect(throws: TranscriptionFixtureError.authenticationFailed) { try await result.text }
        #expect(audio.writer.send(Data([1, 2])) == .terminated)
    }

    @Test func droppingTheIteratorCancelsTheModelStream() async throws {
        let cancelled = AIAbortController()
        let input = AsyncThrowingStream<StreamingTranscriptionPart, Error>.makeStream()
        input.continuation.yield(.transcriptDelta(id: "item-1", delta: "Hel"))
        let model = TranscriptionFixture { _ in
            StreamingTranscriptionResult(stream: input.stream, cancel: {
                cancelled.abort()
                input.continuation.finish()
            })
        }
        let result = AI.streamTranscription(model: model, request: .init(audio: .chunks([]), inputAudioFormat: format))
        for try await part in try result.fullStream {
            #expect(part == .transcriptDelta(id: "item-1", delta: "Hel"))
            break
        }
        #expect(cancelled.signal.isAborted)
        await #expect(throws: AIAbortError.self) { try await result.text }
    }

    @Test func cancellingTheStreamAbortsPendingModelSetup() async throws {
        let setup = AIDelayedPromise<AIAbortSignal>()
        let audio = AIStreamingAudioInput.makeStream()
        let model = TranscriptionFixture { request in
            let signal = try #require(request.abortSignal)
            setup.resolve(signal)
            _ = await signal.waitUntilAborted()
            try signal.throwIfAborted()
            Issue.record("Setup resumed without aborting")
            return fixtureStream([])
        }
        let result = AI.streamTranscription(model: model, request: .init(audio: audio.input, inputAudioFormat: format))
        let stream = try result.fullStream
        let signal = try await setup.value()
        stream.cancel()
        #expect(signal.isAborted)
        #expect(audio.writer.send(Data([1, 2])) == .terminated)
        await #expect(throws: AIAbortError.self) { try await result.text }
    }

    @Test func resolvesTheFinalTextWhileTheClaimedStreamIsBeingRead() async throws {
        let input = AsyncThrowingStream<StreamingTranscriptionPart, Error>.makeStream()
        let model = TranscriptionFixture { _ in StreamingTranscriptionResult(stream: input.stream) }
        let result = AI.streamTranscription(model: model, request: .init(audio: .chunks([]), inputAudioFormat: format))
        var iterator = try result.fullStream.makeAsyncIterator()
        input.continuation.yield(.transcriptDelta(id: "item-1", delta: "Hello"))
        #expect(try await iterator.next() == .transcriptDelta(id: "item-1", delta: "Hello"))
        async let text = result.text
        input.continuation.yield(.finish(finished))
        input.continuation.finish()
        #expect(try await iterator.next() == nil)
        let completed = try await text
        #expect(completed == "Hello")
    }

    @Test func streamFailureDoesNotCancelModelOwnedAudio() async throws {
        let audioCancelled = AIAbortController()
        let providerCancelled = AIAbortController()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let input = AIStreamingAudioInput(audio.stream) { audioCancelled.abort() }
        let request = StreamingTranscriptionRequest(audio: input, inputAudioFormat: format)
        let model = TranscriptionFixture { request in
            var reader = request.audio.makeAsyncIterator()
            let bytes = try await reader.next()
            #expect(bytes == Data([1, 2, 3]))
            return StreamingTranscriptionResult(stream: AsyncThrowingStream { continuation in
                continuation.finish(throwing: TranscriptionFixtureError.authenticationFailed)
            }, cancel: { providerCancelled.abort() })
        }
        audio.continuation.yield(Data([1, 2, 3]))
        defer { audio.continuation.finish() }
        let result = AI.streamTranscription(model: model, request: request)
        await #expect(throws: TranscriptionFixtureError.authenticationFailed) { try await result.text }
        #expect(providerCancelled.signal.isAborted)
        #expect(!audioCancelled.signal.isAborted)
    }

    @Test func countsOnlyConsumedBytesAndKeepsTelemetryCorrelated() async throws {
        let recorder = TranscriptionTelemetryRecorder()
        let model = TranscriptionFixture { request in
            var reader = request.audio.makeAsyncIterator()
            _ = try await reader.next()
            return fixtureStream([
                .streamStart(warnings: warnings),
                .error(message: "recoverable"),
                .finish(finished)
            ], metadata: metadata)
        }
        let result = AI.streamTranscription(
            model: model,
            request: .init(audio: .chunks([Data([1, 2, 3]), Data(repeating: 9, count: 100)]), inputAudioFormat: format),
            telemetry: .init(integrations: [recorder])
        )
        for try await _ in try result.fullStream {}
        let events = await recorder.events
        #expect(events.map(\.kind) == [.start, .end])
        #expect(Set(events.map(\.callID)).count == 1)
        #expect(events.last?.output?["byteLength"] == 3)
        #expect(events.last?.warnings == warnings)
        #expect(events.last?.responseMetadata == metadata)
    }

    @Test func providerFailureRecordsOneCorrelatedTelemetryError() async throws {
        let recorder = TranscriptionTelemetryRecorder()
        let model = TranscriptionFixture { _ in
            StreamingTranscriptionResult(stream: AsyncThrowingStream { continuation in
                continuation.yield(.error(message: "provider quota exceeded"))
                continuation.finish(throwing: TranscriptionFixtureError.authenticationFailed)
            })
        }
        let result = AI.streamTranscription(
            model: model,
            request: .init(audio: .chunks([]), inputAudioFormat: format),
            telemetry: .init(integrations: [recorder])
        )
        let stream = try result.fullStream
        await #expect(throws: TranscriptionFixtureError.authenticationFailed) {
            for try await _ in stream {}
        }
        let events = try await recorder.waitForTerminal()
        #expect(events.map(\.kind) == [.start, .error])
        #expect(Set(events.map(\.callID)).count == 1)
        #expect(events.last?.errorDescription?.contains("authenticationFailed") == true)
    }

    private func transcription(_ parts: [StreamingTranscriptionPart]) -> StreamTranscriptionResult {
        AI.streamTranscription(
            model: TranscriptionFixture { _ in fixtureStream(parts, metadata: metadata) },
            request: .init(audio: .chunks([]), inputAudioFormat: format)
        )
    }
}

private enum TranscriptionFixtureError: Error {
    case authenticationFailed
}

private actor TranscriptionTelemetryRecorder: Telemetry.Integration {
    var events: [Telemetry.Event] = []
    func record(_ event: Telemetry.Event) async { events.append(event) }

    func waitForTerminal() async throws -> [Telemetry.Event] {
        for _ in 0..<100 {
            if events.contains(where: { [.end, .error, .abort].contains($0.kind) }) { return events }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Missing terminal transcription telemetry")
        return events
    }
}

private struct TranscriptionFixture: StreamingTranscriptionModel {
    let providerID = "mock-provider"
    let modelID = "mock-model-id"
    let run: @Sendable (StreamingTranscriptionRequest) async throws -> StreamingTranscriptionResult

    init(_ run: @escaping @Sendable (StreamingTranscriptionRequest) async throws -> StreamingTranscriptionResult) {
        self.run = run
    }

    func stream(_ request: StreamingTranscriptionRequest) async throws -> StreamingTranscriptionResult {
        try await run(request)
    }
}

private func fixtureStream(_ parts: [StreamingTranscriptionPart], metadata: AIResponseMetadata = .init()) -> StreamingTranscriptionResult {
    StreamingTranscriptionResult(stream: AsyncThrowingStream { continuation in
        for part in parts { continuation.yield(part) }
        continuation.finish()
    }, responseMetadata: metadata)
}
