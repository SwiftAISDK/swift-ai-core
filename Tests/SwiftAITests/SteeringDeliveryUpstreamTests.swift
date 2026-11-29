import SwiftAIProvider
import Testing
@testable import SwiftAI

// ai@7.0.184, steering.test.ts and the corresponding generate/stream cases.
@Suite struct SteeringDeliveryUpstreamTests {
    private let routing: [String: JSONValue] = ["anthropic": ["cacheControl": ["type": "ephemeral"]]]

    @Test(arguments: [false, true])
    func matchesTextAndTextPartsInEitherDirection(_ sourceUsesParts: Bool) async throws {
        let steering = AI.experimentalCreateSteering()
        let message = AIMessage.user("hello")
        let receipt = sourceUsesParts ? steering.steer(content: [.text("hello")], id: "original") : steering.steer("hello", id: "original")
        try steering.start()
        #expect(steering.takeMessages() == [message])
        let sent = sourceUsesParts ? AIMessage.user("hello") : AIMessage(role: .user, content: [.text("hello")])
        _ = steering.resolveTakenMessages(stepNumber: 0, sentMessages: [sent])
        #expect(await receipt.value == .delivered(id: "original", message: message, stepNumber: 0))
    }

    @Test(arguments: [false, true])
    func onlyContentChangesRemoveDelivery(_ changeText: Bool) async throws {
        let steering = AI.experimentalCreateSteering()
        let receipt = steering.steer("hello", id: "original")
        try steering.start()
        _ = steering.takeMessages()
        let text = changeText ? "[12:00] hello" : "hello"
        _ = steering.resolveTakenMessages(stepNumber: 0,
            sentMessages: [.init(role: .user, content: [.text(text, providerMetadata: routing)])])
        let expected: AISteeringOutcome = changeText
            ? .notDelivered(id: "original", message: .user("hello"), reason: .removedByPrepareStep)
            : .delivered(id: "original", message: .user("hello"), stepNumber: 0)
        #expect(await receipt.value == expected)
    }

    @Test(arguments: [
        AISteeringNotDeliveredReason.finished, .stopCondition, .waitingForToolResults, .aborted, .error
    ])
    func lateSteersAndQueuesUseEveryRunEndReason(_ reason: AISteeringNotDeliveredReason) async throws {
        let steering = AI.experimentalCreateSteering()
        try steering.start()
        steering.end(reason)
        let steer = await steering.steer("steered after the run", id: "steer").value
        let queued = await steering.queue("queued after the run", id: "queue").value
        #expect(steer == .notDelivered(id: "steer", message: .user("steered after the run"), reason: reason))
        #expect(queued == .notDelivered(id: "queue", message: .user("queued after the run"), reason: reason))
    }

    @Test(arguments: [false, true])
    func prepareStepCanAddProviderOptionsToDeliveredParts(_ streaming: Bool) async throws {
        let steering = AI.experimentalCreateSteering()
        let trace = SteeringTestTrace()
        let text = "I meant Paris, Texas."
        let model = SteeringFixtureModel { request in
            if await trace.begin(request) == 1 { return steeringWeatherResponse }
            return steeringText("It is sunny in Paris, Texas.")
        }
        let tool = steeringWeatherTool { _ in
            await trace.track(steering.steer(text, id: "correction"))
            return "sunny"
        }
        let routing = routing
        let result = try await runSteeringFixture(model, streaming: streaming, steering: steering,
            tools: [tool], maxSteps: 5, stopWhen: [.isStepCount(5)], prepare: { context in
                var request = context.request
                for index in request.messages.indices where request.messages[index].role == .user {
                    request.messages[index].content = request.messages[index].content.map { part in
                        part.text.map { .text($0, providerMetadata: routing) } ?? part
                    }
                }
                return .init(request: request)
            })
        #expect(await steeringTestOutcomes(trace) == [.delivered(id: "correction", message: .user(text), stepNumber: 1)])
        #expect(result.steps[1].experimentalSteeringMessages == [.user(text)])
        #expect(await trace.requests.last?.messages.last?.content == [.text(text, providerMetadata: routing)])
        #expect(result.text == "It is sunny in Paris, Texas.")
    }

    @Test(arguments: [false, true], [false, true])
    func runPropagatesFailureOrAbortToLateSteers(_ streaming: Bool, aborting: Bool) async throws {
        let controller = AIAbortController()
        let steering = AI.experimentalCreateSteering()
        let model = SteeringFixtureModel { _ in
            if aborting {
                controller.abort(reason: "aborted")
                throw AIAbortError(reason: "aborted")
            }
            throw SteeringFixtureError.providerFailure
        }
        let request = LanguageModelRequest(messages: [.user("Hello")], abortSignal: controller.signal)
        do {
            _ = try await runSteeringFixture(model, streaming: streaming, steering: steering, request: request)
            #expect(aborting && streaming)
        } catch {
            #expect(aborting ? isCausedByAbort(error) : error is SteeringFixtureError)
        }
        let reason: AISteeringNotDeliveredReason = aborting ? .aborted : .error
        let steer = await steering.steer(aborting ? "after the abort" : "after the failure", id: "after").value
        #expect(steer == .notDelivered(id: "after", message: .user(aborting ? "after the abort" : "after the failure"), reason: reason))
        if aborting {
            let queued = await steering.queue("queued after the abort", id: "queue").value
            #expect(queued == .notDelivered(id: "queue", message: .user("queued after the abort"), reason: .aborted))
        }
    }
}
