import SwiftAI
import SwiftAIProvider
import Testing

// ai@7.0.184, packages/ai/src/telemetry/gateway-byok-telemetry.test.ts.
// A model fixture permits this check without introducing a Core → Gateway dependency.
@Suite struct ProviderTelemetryCredentialsUpstreamTests {
    @Test func failingLanguageCallRedactsTypedAndOpaqueIntegrationErrors() async throws {
        let recorder = CredentialTestRecorder()
        let model = FailingCredentialFixture()
        let request = LanguageModelRequest(messages: [.user("hello")], providerOptions: credentialOptions)
        await #expect(throws: AIError.gateway(credentialFailure)) {
            _ = try await AI.generateText(model: model, request: request, retryPolicy: .none,
                telemetry: .init(integrations: [recorder]))
        }
        let errors = await recorder.events.filter { $0.kind == .error }
        #expect(errors.count == 1)
        #expect(errors[0].errorDescription == "AI SDK operation failed")
        #expect(!String(describing: await recorder.events).contains(credentialSecret))
        let typed = try #require(await recorder.typedErrors.first)
        #expect(await recorder.typedErrors.count == 1)
        guard case let .gateway(gateway) = typed else {
            Issue.record("Expected a redacted Gateway error")
            return
        }
        #expect(gateway.statusCode == 400)
        #expect(gateway.cause?.requestBody?["providerOptions"]?["gateway"]?["byok"] == nil)
        #expect(gateway.cause?.url == "https://ai-gateway.example")
        #expect(gateway.cause?.requestBody?["providerOptions"]?["gateway"]?["order"] == ["openai"])
    }

    @Test func failingExtractionRedactsIntegrationErrorAndPreservesCallerError() async throws {
        let recorder = CredentialTestRecorder()
        let model = FailingCredentialFixture()
        await #expect(throws: credentialFailure) {
            _ = try await AI.experimentalExtract(model: model, state: "Invoice INV-2041",
                fields: ["invoiceNumber": .init(type: .text)], maxRetries: 0,
                providerOptions: credentialOptions, telemetry: .init(integrations: [recorder]))
        }
        let errors = await recorder.events.filter { $0.kind == .error }
        #expect(errors.count == 1)
        #expect(errors[0].errorDescription == "AI SDK operation failed")
        #expect(!String(describing: await recorder.events).contains(credentialSecret))
    }
}

private let credentialSecret = "sk-byok-telemetry-secret"
private let credentialOptions: [String: JSONValue] = ["gateway": [
    "byok": ["openai": [["apiKey": .string(credentialSecret)]]], "order": ["openai"]
]]
private let credentialFailure = GatewayError(
    type: .invalidRequestError, message: "bad request", statusCode: 400,
    cause: .init(provider: "gateway", url: "https://ai-gateway.example/endpoint?private=key",
        requestBody: ["providerOptions": .object(credentialOptions)],
        statusCode: 400, responseBody: #"{"error":{"message":"bad request"}}"#)
)

private struct FailingCredentialFixture: LanguageModel, AIExtractionModelV4, AITelemetryRedactingModel {
    let providerID = "gateway"
    let modelID = "openai/gpt-5"
    let supportedFieldTypes = [AIExtractionFieldType.text]

    var telemetryRedactor: AITelemetryRedactor? {
        { value in
            guard var body = value.objectValue, var options = body["providerOptions"]?.objectValue,
                  var gateway = options["gateway"]?.objectValue else { return value }
            gateway["byok"] = nil
            options["gateway"] = .object(gateway)
            body["providerOptions"] = .object(options)
            return .object(body)
        }
    }

    func generate(_ request: LanguageModelRequest) async throws -> TextGenerationResult {
        #expect(request.providerOptions == credentialOptions)
        throw AIError.gateway(credentialFailure)
    }

    func doExtract(_ options: AIExtractionModelV4CallOptions) async throws -> AIExtractionModelV4Result {
        #expect(options.providerOptions == credentialOptions)
        throw credentialFailure
    }
}

private actor CredentialTestRecorder: Telemetry.Integration {
    var events: [Telemetry.Event] = []
    var typedErrors: [AIError] = []

    func record(_ event: Telemetry.Event) async { events.append(event) }

    func executeLanguageModelCall<Output: Sendable>(_ context: Telemetry.LanguageModelCallContext<Output>) async throws -> Output {
        do { return try await context.execute() }
        catch {
            if let typed = error as? AIError { typedErrors.append(typed) }
            throw error
        }
    }
}
