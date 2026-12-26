import Foundation
import Testing
import SwiftAI
import SwiftAIProvider

// ai@7.1.1 translate/stream-translate.test.ts.
@Suite struct SpeechTranslationUpstreamTests {
    private var request: SpeechTranslationRequest {
        .init(audio: .chunks([Data([1, 2, 3])]), inputAudioFormat: .init(mediaType: "audio/pcm", sampleRate: 24_000), targetLanguage: "es")
    }

    @Test func forwardsOptionsAndStreamsTranslationPartsAndResponse() async throws {
        var request = self.request
        request.sourceLanguage = "en"
        request.includeRawChunks = true
        request.headers = ["User-Agent": "example"]
        request.providerOptions = ["test": ["native": true]]
        let warnings = [AIWarning(type: "unsupported", feature: "sourceLanguage")]
        let response = AIResponseMetadata(timestamp: Date(timeIntervalSince1970: 1), modelID: "wire-model", headers: ["x-request-id": "value"])
        let model = TranslationFixture { observed in
            #expect(observed.targetLanguage == "es")
            #expect(observed.sourceLanguage == "en")
            #expect(observed.includeRawChunks)
            #expect(observed.headers["user-agent"] == "example ai/7.1.20")
            #expect(observed.providerOptions == ["test": ["native": true]])
            return modelResult([
                .streamStart(warnings: warnings),
                .responseMetadata(response),
                .raw(["frame": "provider"]),
                .sourceTranscriptDelta(id: "id", delta: "Hello"),
                .outputTextDelta(id: "id", delta: "Hola"),
                .finish(.init(sourceText: "Hello", outputText: "Hola", durationInSeconds: 0.5,
                              usage: ["inputAudioTokens": 10], providerMetadata: ["test": ["sample": true]]))
            ])
        }
        let result = AI.streamSpeechTranslation(model: model, request: request)
        let stream = try result.fullStream
        #expect(throws: AIError.self) { try result.fullStream }
        var count = 0
        for try await part in stream {
            if count == 0 {
                guard case let .raw(raw) = part else { Issue.record("Expected raw provider frame"); return }
                #expect(raw == ["frame": "provider"])
            }
            count += 1
        }
        #expect(count == 3)
        #expect(try await result.sourceText == "Hello")
        #expect(try await result.translationText == "Hola")
        #expect(try await result.durationInSeconds == 0.5)
        #expect(try await result.usage == ["inputAudioTokens": 10])
        #expect(try await result.providerMetadata == ["test": ["sample": true]])
        #expect(try await result.warnings == warnings)
        #expect(try await result.response == response)
    }

    @Test(arguments: [false, true])
    func attachesProviderCauseToEmptyTranslation(_ hasFinish: Bool) async throws {
        let providerError = AISpeechTranslationStreamError("provider quota exceeded")
        var parts: [SpeechTranslationPart] = [.streamStart(warnings: []), .error(providerError)]
        if hasFinish { parts.append(.finish(.init(sourceText: "", outputText: ""))) }
        let model = TranslationFixture(parts)
        let result = AI.streamSpeechTranslation(model: model, request: request)
        do { _ = try await result.translationText; Issue.record("Expected a missing translation error") }
        catch let error as AINoTranslationGeneratedError {
            #expect((error.cause as? AISpeechTranslationStreamError)?.message == providerError.message)
            #expect(error.response.modelID == model.modelID)
        }
        #expect(try await result.warnings.isEmpty)
        #expect(throws: AIError.self) { try result.fullStream }
    }

    @Test func permitsAudioOnlyAndRecoversAfterProviderError() async throws {
        let audio = AI.streamSpeechTranslation(model: TranslationFixture([
            .audio(audio: Data([1, 2]), format: .init(mediaType: "audio/pcm", sampleRate: 24_000)),
            .finish(.init(sourceText: "", outputText: ""))
        ]), request: request)
        #expect(try await audio.translationText == "")
        #expect(try await audio.sourceText == "")
        let recovered = AI.streamSpeechTranslation(model: TranslationFixture([
            .error(AISpeechTranslationStreamError("provider quota exceeded")),
            .finish(.init(sourceText: "Hello", outputText: "Hola"))
        ]), request: request)
        async let text = recovered.translationText
        var errors: [String] = []
        // Claim the stream on a separate result to test error forwarding in
        // addition to automatic draining through the final property.
        let parts = AI.streamSpeechTranslation(model: TranslationFixture([
            .error(AISpeechTranslationStreamError("provider quota exceeded")),
            .finish(.init(sourceText: "Hello", outputText: "Hola"))
        ]), request: request)
        for try await part in try parts.fullStream {
            if case let .error(error) = part { errors.append(String(describing: error)) }
        }
        #expect(errors == ["provider quota exceeded"])
        #expect(try await text == "Hola")
    }

    @Test func preservesResolvedSummaryWhenTheStreamFailsLater() async throws {
        let model = TranslationFixture { _ in
            modelResult([.finish(.init(sourceText: "Hello", outputText: "Hola"))],
                        error: AISpeechTranslationStreamError("late error"))
        }
        let result = AI.streamSpeechTranslation(model: model, request: request)
        let stream = try result.fullStream
        await #expect(throws: AISpeechTranslationStreamError.self) {
            for try await _ in stream {}
        }
        #expect(try await result.translationText == "Hola")
    }

    @Test func failedSetupCancelsTheCallerAudioProducer() async throws {
        let model = TranslationFixture { _ in throw AISpeechTranslationStreamError("setup failed") }
        let pipe = AIStreamingAudioInput.makeStream()
        var request = self.request
        request.audio = pipe.input
        let result = AI.streamSpeechTranslation(model: model, request: request)
        await #expect(throws: AISpeechTranslationStreamError.self) { try await result.translationText }
        #expect(pipe.writer.send(Data([1, 2])) == .terminated)
    }

    @Test(arguments: [false, true])
    func finalTranscriptKeepsLatestProviderErrorWhenNoTranscriptArrives(_ sendsEmptyFinish: Bool) async throws {
        let metadata = AIResponseMetadata(modelID: "test-transcribe", headers: ["x-test": "value"])
        let raw: JSONValue = ["error": ["message": "provider quota exceeded"]]
        let result = StreamingTranscriptionResult(stream: AsyncThrowingStream { continuation in
            continuation.yield(.streamStart(warnings: []))
            continuation.yield(.responseMetadata(metadata))
            continuation.yield(.raw(raw))
            continuation.yield(.error(message: "provider quota exceeded", rawValue: raw))
            if sendsEmptyFinish { continuation.yield(.finish(.init(text: ""))) }
            continuation.finish()
        })
        do { _ = try await result.finalTranscript(); Issue.record("Expected a missing transcript error") }
        catch let error as AINoTranscriptGeneratedError {
            #expect(error.responses == [metadata])
            let cause = try #require(error.cause as? AIStreamingTranscriptionError)
            #expect(cause.message == "provider quota exceeded")
            #expect(cause.rawValue == raw)
        }
    }
}

private struct TranslationFixture: SpeechTranslationModel {
    let modelID = "fixture"
    let providerID = "test"
    let operation: @Sendable (SpeechTranslationRequest) async throws -> SpeechTranslationModelResult
    init(_ operation: @escaping @Sendable (SpeechTranslationRequest) async throws -> SpeechTranslationModelResult) { self.operation = operation }
    init(_ parts: [SpeechTranslationPart]) { self.init { _ in modelResult(parts) } }
    func stream(_ request: SpeechTranslationRequest) async throws -> SpeechTranslationModelResult { try await operation(request) }
}

private func modelResult(_ parts: [SpeechTranslationPart], error: (any Error)? = nil) -> SpeechTranslationModelResult {
    .init(stream: AsyncThrowingStream { continuation in
        for part in parts { continuation.yield(part) }
        continuation.finish(throwing: error)
    })
}
