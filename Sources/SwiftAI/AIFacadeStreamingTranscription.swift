import Foundation
import SwiftAIProvider
import SwiftAITransport
import SwiftAIProviderUtilities


extension AI {
    /// Starts a single-consumer transcription session with asynchronous final results.
    public static func streamTranscription(
        model: any StreamingTranscriptionModel,
        request: StreamingTranscriptionRequest,
        telemetry: Telemetry.Options? = nil
    ) -> StreamTranscriptionResult {
        StreamTranscriptionResult(model: model, request: request, telemetry: telemetry)
    }

    public static func streamTranscribe(model: any StreamingTranscriptionModel, request: StreamingTranscriptionRequest,
                                        telemetry: Telemetry.Options? = nil) async throws -> StreamingTranscriptionResult {
        guard let trace = StreamingTranscriptionTelemetry(model: model, request: request, options: telemetry) else {
            return try await model.stream(request)
        }
        var observed = request
        observed.audio = trace.countedAudio
        await trace.start()
        let result: StreamingTranscriptionResult
        do { result = try await model.stream(observed) }
        catch {
            await trace.fail(error)
            throw error
        }
        let pump = AIStreamingTranscriptionPump()
        let stream = AsyncThrowingStream<StreamingTranscriptionPart, Error> { continuation in
            let task = Task {
                var warnings: [AIWarning] = []
                var responseMetadata = result.responseMetadata
                do {
                    for try await part in result.stream {
                        try Task.checkCancellation()
                        switch part {
                        case let .streamStart(value): warnings = value
                        case let .responseMetadata(value): responseMetadata = value
                        case let .finish(finish): await trace.finish(finish, response: responseMetadata, warnings: warnings)
                        case let .error(message, _): await trace.fail(message: message, kind: .error)
                        default: break
                        }
                        continuation.yield(part)
                    }
                    continuation.finish()
                } catch {
                    await trace.fail(error)
                    continuation.finish(throwing: error)
                }
            }
            pump.set(task)
            continuation.onTermination = { termination in
                task.cancel()
                if case .cancelled = termination {
                    result.cancel()
                    Task { await trace.fail(nil) }
                }
            }
        }
        return StreamingTranscriptionResult(
            stream: stream, requestMetadata: result.requestMetadata, responseMetadata: result.responseMetadata,
            cancel: {
                result.cancel()
                pump.cancel()
                Task { await trace.fail(nil) }
            }
        )
    }
}

struct StreamingTranscriptionTelemetry: Sendable {
    private let dispatcher: TelemetryDispatcher
    private let options: Telemetry.Options?
    private let providerID: String
    private let modelID: String
    private let input: JSONValue
    private let started = DispatchTime.now().uptimeNanoseconds
    private let callID = UUID().uuidString
    private let operationID = "ai.streamTranscribe"
    private let counter = AIStreamingAudioByteCounter()
    private let terminal = AIStreamTerminalState()
    let audio: AIStreamingAudioInput

    init?(model: any StreamingTranscriptionModel, request: StreamingTranscriptionRequest, options: Telemetry.Options?) {
        let dispatcher = TelemetryDispatcher(options: options, redactor: (model as? any AITelemetryRedactingModel)?.telemetryRedactor)
        guard dispatcher.isEnabled else { return nil }
        self.dispatcher = dispatcher
        self.options = options
        providerID = model.providerID
        modelID = model.modelID
        audio = request.audio
        input = .object([
            "mediaType": .string(request.inputAudioFormat.mediaType),
            "sampleRate": request.inputAudioFormat.sampleRate.map { .number(Double($0)) },
            "providerOptions": request.providerOptions.isEmpty ? nil : .object(request.providerOptions),
            "headers": headersTelemetryJSON(request.headers)
        ])
    }

    var countedAudio: AIStreamingAudioInput {
        audio.observingChunks { counter.add($0.count) }
    }

    func start() async {
        await dispatcher.record(telemetryEvent(kind: .start, callID: callID, operationID: operationID,
                                               providerID: providerID, modelID: modelID, options: options, input: input))
    }

    func finish(_ finish: StreamingTranscriptionFinish, response: AIResponseMetadata, warnings: [AIWarning]) async {
        guard await terminal.claimTerminalEvent() else { return }
        var event = telemetryEvent(
            kind: .end, callID: callID, operationID: operationID, providerID: providerID, modelID: modelID, options: options,
            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started,
            output: .object([
                "text": .string(finish.text), "byteLength": .number(Double(counter.value)),
                "segmentCount": .number(Double(finish.segments.count)), "language": finish.language.map(JSONValue.string),
                "durationInSeconds": finish.durationInSeconds.map(JSONValue.number)
            ]),
            warnings: warnings, providerMetadata: finish.providerMetadata, responseMetadata: response
        )
        event.providerUsage = finish.usage
        await dispatcher.record(event)
    }

    func fail(_ error: (any Error)?) async {
        let kind: Telemetry.Event.Kind = error.map { isCancellationTelemetryError($0) ? .abort : .error } ?? .abort
        await fail(message: error.map { String(describing: $0) }, kind: kind)
    }

    func fail(message: String?, kind: Telemetry.Event.Kind) async {
        guard await terminal.claimTerminalEvent() else { return }
        await dispatcher.record(telemetryEvent(
            kind: kind, callID: callID, operationID: operationID, providerID: providerID, modelID: modelID, options: options,
            durationNanoseconds: DispatchTime.now().uptimeNanoseconds - started, errorDescription: message
        ))
    }
}

private final class AIStreamingTranscriptionPump: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    func set(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
    func cancel() { lock.withLock { task?.cancel(); task = nil } }
}

private final class AIStreamingAudioByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add(_ bytes: Int) { lock.withLock { count += bytes } }
    var value: Int { lock.withLock { count } }
}
