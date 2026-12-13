import Testing
import SwiftAIProvider
@testable import SwiftAI

private actor ObjectStreamRecorder: Telemetry.Integration {
    var events: [Telemetry.Event] = []
    var finishes = 0
    func record(_ event: Telemetry.Event) { events.append(event) }
    func finish() { finishes += 1 }
}

@Test func cancellationReturningNilMustNotFinishObjectStream() async throws {
    let recorder = ObjectStreamRecorder()
    let stream: AsyncThrowingStream<ObjectStreamPart<String>, Error> = objectStreamWithTelemetry(
        makeStream: {
            AsyncThrowingStream(unfolding: {
                // A cancelled AsyncThrowingStream iterator can return nil without throwing.
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            })
        },
        operationID: "ai.streamObject", providerID: "mock", modelID: "cancel-at-eof",
        input: nil, retryPolicy: .none, telemetry: .init(integrations: [recorder]),
        callbacks: .init(onStepFinish: { _ in await recorder.finish() })
    )
    for try await _ in stream { Issue.record("Unexpected part after cancellation") }
    let events = await recorder.events
    #expect(events.map(\.kind) == [.start, .abort])
    #expect(events.last?.errorDescription?.contains("cancelled") == true)
    #expect(await recorder.finishes == 0)
}
