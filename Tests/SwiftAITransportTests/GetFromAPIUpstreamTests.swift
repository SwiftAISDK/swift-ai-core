import Foundation
import SwiftAIProvider
import SwiftAITransport
import Testing

// @ai-sdk/provider-utils 5.0.92, get-from-api.test.ts. Swift separates the
// response handler and the validated download path from the raw GET helper.
private let getResponseBody = Data(#"{"name":"test","value":123}"#.utf8)
private let getURL = URL(string: "https://api.test.com/data")!
private let getResponseHeaders = ["content-type": "application/json", "authorization": "Bearer test", "user-agent": "test-env"]

@Test func getFromAPIPreservesResponseAndUsesGETWithPreparedHeaders() async throws {
    let mock = RecordingTransport(response: .init(statusCode: 200, headers: getResponseHeaders, body: getResponseBody))
    let headers = withUserAgentSuffix(normalizeHeaders(["Authorization": "Bearer test", "X-Remove": nil]),
                                      "ai-sdk-provider-utils/0.0.0-test", "test-env")
    let (request, response) = try await getFromAPI(url: getURL, transport: mock, headers: headers)
    #expect(response.statusCode == 200)
    #expect(try response.jsonValue() == ["name": "test", "value": 123])
    #expect(response.headers == getResponseHeaders)
    #expect(request.method == "GET")
    #expect(request.body == nil && request.url == getURL && !request.followRedirects)
    #expect(request.headers == ["authorization": "Bearer test", "user-agent": "ai-sdk-provider-utils/0.0.0-test test-env"])
    #expect(await mock.requests().count == 1)
}

@Test func getFromAPIUsesNativeStatusAndResponseValidation() async throws {
    let mock = RecordingTransport(responses: [
        .init(statusCode: 404, headers: getResponseHeaders, body: Data(#"{"error":"Not Found"}"#.utf8)),
        .init(statusCode: 200, headers: getResponseHeaders, body: Data("{".utf8))
    ])
    let (_, failure) = try await getFromAPI(url: getURL, transport: mock)
    let error = try #require(apiCallError(provider: "test", response: failure).apiCallError)
    #expect(error.statusCode == 404)
    #expect(error.responseBody == #"{"error":"Not Found"}"#)
    #expect(error.responseHeaders["content-type"] == "application/json")
    let (_, malformed) = try await getFromAPI(url: getURL, transport: mock)
    #expect(throws: (any Error).self) { try malformed.jsonValue() }
}

private struct GETNetworkFailure: AITransport {
    func send(_ request: AIHTTPRequest) async throws -> AIHTTPResponse {
        #expect(request.method == "GET")
        throw URLError(.cannotConnectToHost)
    }
}

private struct GETAbortedFactory: AITransport {
    let controller: AIAbortController
    func send(_ request: AIHTTPRequest) async throws -> AIHTTPResponse {
        #expect(request.abortSignal === controller.signal)
        controller.abort(reason: "Aborted")
        try request.abortSignal?.throwIfAborted()
        Issue.record("Aborted request should fail")
        return .init(statusCode: 200, headers: [:], body: getResponseBody)
    }
}

@Test func getFromAPIPreservesAbortAndNetworkFailures() async throws {
    await #expect(throws: URLError(.cannotConnectToHost)) {
        try await getFromAPI(url: getURL, transport: GETNetworkFailure())
    }
    let abort = AIAbortController()
    await #expect(throws: AIAbortError(reason: "Aborted")) {
        try await getFromAPI(url: getURL, transport: GETAbortedFactory(controller: abort), abortSignal: abort.signal)
    }
}

@Test func getFromAPIAllowsExplicitlyConfiguredLocalRequests() async throws {
    let url = try #require(URL(string: "http://127.0.0.1/file"))
    let mock = RecordingTransport(response: .init(statusCode: 200, headers: [:], body: getResponseBody))
    let (request, response) = try await getFromAPI(url: url, transport: mock)
    #expect(try response.jsonValue() == ["name": "test", "value": 123])
    #expect(await mock.requests().count == 1)
    #expect(request.url == url)
}
