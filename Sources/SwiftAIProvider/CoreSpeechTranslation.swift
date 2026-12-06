import Foundation

public struct SpeechTranslationRequest: Sendable {
    public var audio: AIStreamingAudioInput
    public var inputAudioFormat: AIStreamingAudioFormat
    public var targetLanguage: String
    public var sourceLanguage: String?
    public var outputAudioFormat: AIStreamingAudioFormat?
    public var providerOptions: [String: JSONValue]
    public var headers: [String: String]
    public var includeRawChunks: Bool
    public var abortSignal: AIAbortSignal?

    public init(
        audio: AIStreamingAudioInput, inputAudioFormat: AIStreamingAudioFormat, targetLanguage: String,
        sourceLanguage: String? = nil, outputAudioFormat: AIStreamingAudioFormat? = nil,
        providerOptions: [String: JSONValue] = [:], headers: [String: String] = [:],
        includeRawChunks: Bool = false, abortSignal: AIAbortSignal? = nil
    ) {
        self.audio = audio
        self.inputAudioFormat = inputAudioFormat
        self.targetLanguage = targetLanguage
        self.sourceLanguage = sourceLanguage
        self.outputAudioFormat = outputAudioFormat
        self.providerOptions = providerOptions
        self.headers = headers
        self.includeRawChunks = includeRawChunks
        self.abortSignal = abortSignal
    }
}

public struct SpeechTranslationFinish: Equatable, Sendable {
    public var sourceText: String
    public var outputText: String
    public var durationInSeconds: Double?
    public var usage: [String: JSONValue]?
    public var providerMetadata: [String: JSONValue]

    public init(
        sourceText: String, outputText: String, durationInSeconds: Double? = nil,
        usage: [String: JSONValue]? = nil, providerMetadata: [String: JSONValue] = [:]
    ) {
        self.sourceText = sourceText
        self.outputText = outputText
        self.durationInSeconds = durationInSeconds
        self.usage = usage
        self.providerMetadata = providerMetadata
    }
}

public enum SpeechTranslationPart: Sendable {
    case streamStart(warnings: [AIWarning])
    case audio(id: String? = nil, audio: Data, format: AIStreamingAudioFormat, providerMetadata: [String: JSONValue] = [:])
    case outputTextDelta(id: String? = nil, delta: String, providerMetadata: [String: JSONValue] = [:])
    case outputTextFinal(id: String? = nil, text: String, providerMetadata: [String: JSONValue] = [:])
    case sourceTranscriptDelta(id: String? = nil, delta: String, providerMetadata: [String: JSONValue] = [:])
    case sourceTranscriptPartial(id: String? = nil, text: String, startSecond: Double? = nil, endSecond: Double? = nil,
                                 channelIndex: Int? = nil, providerMetadata: [String: JSONValue] = [:])
    case sourceTranscriptFinal(id: String? = nil, text: String, startSecond: Double? = nil, endSecond: Double? = nil,
                               channelIndex: Int? = nil, providerMetadata: [String: JSONValue] = [:])
    case responseMetadata(AIResponseMetadata)
    case finish(SpeechTranslationFinish)
    case raw(JSONValue)
    case error(any Error)
}

public struct SpeechTranslationModelResult: Sendable {
    public var stream: AsyncThrowingStream<SpeechTranslationPart, Error>
    public var requestMetadata: AIRequestMetadata
    public var responseMetadata: AIResponseMetadata
    private let cancelOperation: @Sendable () -> Void

    public init(
        stream: AsyncThrowingStream<SpeechTranslationPart, Error>,
        requestMetadata: AIRequestMetadata = .init(), responseMetadata: AIResponseMetadata = .init(),
        cancel: @escaping @Sendable () -> Void = {}
    ) {
        self.stream = stream
        self.requestMetadata = requestMetadata
        self.responseMetadata = responseMetadata
        self.cancelOperation = cancel
    }

    public func cancel() { cancelOperation() }
}

public protocol SpeechTranslationModel: Sendable {
    var providerID: String { get }
    var modelID: String { get }
    func stream(_ request: SpeechTranslationRequest) async throws -> SpeechTranslationModelResult
}

public protocol AISpeechTranslationProvider: AIProvider {
    func speechTranslationModel(_ modelID: String) throws -> any SpeechTranslationModel
}

public struct AINoTranslationGeneratedError: Error, Sendable, CustomStringConvertible {
    public var response: AIResponseMetadata
    public var cause: (any Error)?

    public init(response: AIResponseMetadata = .init(), cause: (any Error)? = nil) {
        self.response = response
        self.cause = cause
    }

    public var description: String { "No speech translation was generated." }
}

public struct AISpeechTranslationStreamError: Error, Sendable, CustomStringConvertible {
    public var message: String
    public var closeMetadata: AIDuplexWebSocketCloseMetadata?

    public init(_ message: String, closeMetadata: AIDuplexWebSocketCloseMetadata? = nil) {
        self.message = message
        self.closeMetadata = closeMetadata
    }

    public var description: String {
        guard let closeMetadata else { return message }
        let reason = closeMetadata.reason.map { ", reason: \($0)" } ?? ""
        return "\(message) (code \(closeMetadata.code)\(reason))."
    }
}
