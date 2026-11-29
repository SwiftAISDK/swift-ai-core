import Foundation
import SwiftAIProvider
import SwiftAITransport
import Testing

// @ai-sdk/provider-utils@5.0.85, 0411a13df36b20bf6c67c82c1056e99d0e48257b.
@Suite struct ServerSentEventLimitUpstreamTests {
    @Test func parsesTwoJSONEventsWithAnExplicitDoneMarker() async throws {
        let chunks = [#"data: {"value":"a"}"# + "\n\ndata: {\"va", "lue\":\"b\"}\n\ndata: [DONE]\n\n"]
        let response = response(from: chunks)
        var events: [JSONValue] = []
        for try await event in serverSentEvents(from: response) {
            if event.data == "[DONE]" { break }
            events.append(try JSONDecoder().decode(JSONValue.self, from: Data(event.data.utf8)))
        }
        #expect(events == [["value": "a"], ["value": "b"]])
    }

    @Test(arguments: [15, 14])
    func comparesTheBufferedBoundary(_ maximum: Int) async throws {
        let response = response(from: ["data: {\"value\":", "\"a\"}\n\n"])
        var iterator = serverSentEvents(from: response, maxEventSize: maximum).makeAsyncIterator()
        if maximum == 14 {
            await #expect(throws: AIServerSentEventSizeError(maxEventSize: 14)) { _ = try await iterator.next() }
        } else {
            let event = try #require(try await iterator.next())
            #expect(try JSONDecoder().decode(JSONValue.self, from: Data(event.data.utf8)) == ["value": "a"])
            #expect(try await iterator.next() == nil)
        }
    }

    @Test(arguments: [50, 1000, nil] as [Int?])
    func checksResponseOverloadWithAndWithoutAnOverride(_ limit: Int?) async throws {
        let event = "data: {\"value\":\"\(String(repeating: "x", count: 100))\"}\n\n"
        let response = response(from: [String(event.prefix(60)), String(event.dropFirst(60))])
        let sequence = limit.map { serverSentEvents(from: response, maxEventSize: $0) } ?? serverSentEvents(from: response)
        var iterator = sequence.makeAsyncIterator()
        if limit == 50 {
            await #expect(throws: AIServerSentEventSizeError(maxEventSize: 50)) { _ = try await iterator.next() }
        } else {
            let result = try #require(try await iterator.next())
            #expect(try JSONDecoder().decode(JSONValue.self, from: Data(result.data.utf8))["value"] == .string(String(repeating: "x", count: 100)))
        }
    }

    @Test func fullFieldCanUseExactPayloadBudget() async throws {
        let response = response(from: ["data: ", "abcdefgh\n\n"])
        var iterator = serverSentEvents(from: response, maxEventSize: 8).makeAsyncIterator()
        #expect(try await iterator.next()?.data == "abcdefgh")
        #expect(try await iterator.next() == nil)
    }

    @Test(arguments: ["event: abcdefghijklmnop\n", "id: abcdefghijklmnop\n", "event: update\nid: abcdefgh\n"])
    func fullyTerminatedMetadataCannotOverflowTheBudget(_ prefix: String) async throws {
        let fixture = RepeatingSSEBody(first: prefix, repeated: Data("data: ignored\n\n".utf8), repeatCount: 1)
        var iterator = serverSentEvents(from: fixture.response, maxEventSize: 12).makeAsyncIterator()
        await #expect(throws: AIServerSentEventSizeError(maxEventSize: 12)) { _ = try await iterator.next() }
        #expect(fixture.cancelled)
    }

    @Test func readsAnEventNearTheDefaultLimit() async throws {
        let fixture = RepeatingSSEBody(first: #"data: ""#, repeated: Data(repeating: 97, count: mebibyte),
            repeatCount: 63, last: "\"\n\n")
        var iterator = serverSentEvents(from: fixture.response).makeAsyncIterator()
        let event = try #require(try await iterator.next())
        let result = try JSONDecoder().decode(String.self, from: Data(event.data.utf8))
        #expect(result.utf8.count == 63 * mebibyte)
        #expect(try await iterator.next() == nil)
        #expect(!fixture.cancelled)
    }

    @Test(arguments: [true, false])
    func cancelsUnclosedLineOrEventAtTheDefaultLimit(_ singleLine: Bool) async throws {
        let whitespace = Data(repeating: 32, count: mebibyte)
        let fixture = RepeatingSSEBody(first: singleLine ? "data: " : "data: {\n",
            repeated: singleLine ? whitespace : Data("data: ".utf8) + whitespace + Data("\n".utf8),
            repeatCount: 80)
        var iterator = serverSentEvents(from: fixture.response).makeAsyncIterator()
        let limit = 64 * mebibyte
        await #expect(throws: AIServerSentEventSizeError(maxEventSize: limit)) { _ = try await iterator.next() }
        #expect(fixture.cancelled)
        #expect(fixture.sentBytes > limit && fixture.sentBytes < limit + 8 * mebibyte)
        #expect(try await iterator.next() == nil)
    }

    private func response(from chunks: [String]) -> AIHTTPStreamResponse {
        AIHTTPStreamResponse(statusCode: 200, body: AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
            continuation.finish()
        })
    }
}

private let mebibyte = 1024 * 1024

private final class RepeatingSSEBody: @unchecked Sendable {
    private let lock = NSLock()
    private let first: Data
    private let repeated: Data
    private let repeatCount: Int
    private let last: Data?
    private var readCount = 0
    private var didCancel = false
    private var byteCount = 0

    init(first: String, repeated: Data, repeatCount: Int, last: String? = nil) {
        self.first = Data(first.utf8)
        self.repeated = repeated
        self.repeatCount = repeatCount
        self.last = last.map { Data($0.utf8) }
    }

    var cancelled: Bool { lock.withLock { didCancel } }
    var sentBytes: Int { lock.withLock { byteCount } }

    var response: AIHTTPStreamResponse {
        AIHTTPStreamResponse(statusCode: 200, body: AsyncThrowingStream(unfolding: { self.next() }),
            cancelBody: { self.lock.withLock { self.didCancel = true } })
    }

    private func next() -> Data? {
        lock.withLock {
            guard !didCancel, readCount <= repeatCount + 1 else { return nil }
            defer { readCount += 1 }
            let chunk = readCount == 0 ? first : readCount <= repeatCount ? repeated : last
            byteCount += chunk?.count ?? 0
            return chunk
        }
    }
}
