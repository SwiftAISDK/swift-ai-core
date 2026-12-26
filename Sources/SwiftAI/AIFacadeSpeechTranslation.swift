import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities

extension AI {
    public static func streamSpeechTranslation(
        model: any SpeechTranslationModel, request: SpeechTranslationRequest
    ) -> StreamingSpeechTranslationResult {
        let engine = MediaStreamResultEngine<SpeechTranslationPart, SpeechTranslationFinish>(
            operation: "Speech translation", providerID: model.providerID, modelID: model.modelID,
            input: request.audio, abortSignal: request.abortSignal,
            connect: { signal in
                var observed = request
                observed.abortSignal = signal
                observed.headers = withUserAgentSuffix(request.headers, "ai/7.1.20")
                let result = try await model.stream(observed)
                return MediaStreamSource(stream: result.stream, responseMetadata: result.responseMetadata, cancel: result.cancel)
            },
            inspect: { part in
                switch part {
                case let .streamStart(warnings): .start(warnings)
                case let .responseMetadata(metadata): .responseMetadata(metadata)
                case let .audio(_, data, _, _): .content(hasOutput: !data.isEmpty)
                case let .error(error): .error(error)
                case let .finish(finish): .finish(finish, hasOutput: !finish.outputText.isEmpty)
                default: .content()
                }
            },
            missingResult: { AINoTranslationGeneratedError(response: $0, cause: $1) }
        )
        return StreamingSpeechTranslationResult(engine: engine)
    }
}

/// Translation parts and final properties share a single stream consumer.
/// Reading a final property first drains the stream without storing audio.
public struct StreamingSpeechTranslationResult: Sendable {
    fileprivate let engine: MediaStreamResultEngine<SpeechTranslationPart, SpeechTranslationFinish>

    public var fullStream: SpeechTranslationPartStream {
        get throws { try engine.stream() }
    }
    public var sourceText: String { get async throws { try await engine.summary().finish.sourceText } }
    public var translationText: String { get async throws { try await engine.summary().finish.outputText } }
    public var durationInSeconds: Double? { get async throws { try await engine.summary().finish.durationInSeconds } }
    public var usage: [String: JSONValue]? { get async throws { try await engine.summary().finish.usage } }
    public var providerMetadata: [String: JSONValue] { get async throws { try await engine.summary().finish.providerMetadata } }
    public var response: AIResponseMetadata { get async throws { try await engine.summary().response } }
    public var warnings: [AIWarning] { get async throws { try await engine.warnings() } }
    public func cancel() { engine.cancel() }
}

public typealias SpeechTranslationPartStream = AIMediaPartStream<SpeechTranslationPart>
