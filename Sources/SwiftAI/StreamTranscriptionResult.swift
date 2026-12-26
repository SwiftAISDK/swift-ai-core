import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities

/// Claim `fullStream` before awaiting the final properties to read both.
/// Awaiting a property first drains the provider stream without retaining its parts.
public struct StreamTranscriptionResult: Sendable {
    private let engine: MediaStreamResultEngine<StreamingTranscriptionPart, StreamingTranscriptionFinish>

    init(model: any StreamingTranscriptionModel, request: StreamingTranscriptionRequest, telemetry: Telemetry.Options?) {
        let trace = StreamingTranscriptionTelemetry(model: model, request: request, options: telemetry)
        engine = MediaStreamResultEngine(
            operation: "Transcription", providerID: model.providerID, modelID: model.modelID,
            input: request.audio, abortSignal: request.abortSignal,
            connect: { signal in
                var observed = request
                observed.abortSignal = signal
                observed.headers = withUserAgentSuffix(request.headers, "ai/7.1.20")
                if let trace {
                    observed.audio = trace.countedAudio
                    await trace.start()
                }
                let result = try await model.stream(observed)
                return MediaStreamSource(stream: result.stream, responseMetadata: result.responseMetadata, cancel: result.cancel)
            },
            inspect: { part in
                switch part {
                case let .streamStart(warnings): .start(warnings)
                case let .responseMetadata(metadata): .responseMetadata(metadata)
                case let .error(message, rawValue):
                    .error(AIStreamingTranscriptionError(provider: model.providerID, message: message, rawValue: rawValue))
                case let .finish(finish): .finish(finish, hasOutput: !finish.text.isEmpty)
                default: .content()
                }
            },
            missingResult: { AINoTranscriptGeneratedError(responses: [$0], cause: $1) },
            onFinish: { finish, response, warnings in await trace?.finish(finish, response: response, warnings: warnings) },
            onError: { error in await trace?.fail(error) }
        )
    }

    public var fullStream: TranscriptionPartStream {
        get throws { try engine.stream() }
    }
    public var text: String { get async throws { try await finalTranscript().text } }
    public var segments: [TranscriptionSegment] { get async throws { try await finalTranscript().segments } }
    public var language: String? { get async throws { try await finalTranscript().language } }
    public var durationInSeconds: Double? { get async throws { try await finalTranscript().durationInSeconds } }
    public var usage: [String: JSONValue]? { get async throws { try await finalTranscript().usage } }
    public var providerMetadata: [String: JSONValue] { get async throws { try await finalTranscript().providerMetadata } }
    public var responses: [AIResponseMetadata] { get async throws { [try await engine.summary().response] } }
    public var warnings: [AIWarning] { get async throws { try await engine.warnings() } }

    public func finalTranscript() async throws -> StreamingTranscriptionFinish { try await engine.summary().finish }
    public func cancel() { engine.cancel() }
}

public typealias TranscriptionPartStream = AIMediaPartStream<StreamingTranscriptionPart>
