import Foundation
import SwiftAIProvider


public func serverSentEvents(from body: AsyncThrowingStream<Data, Error>) -> IncrementalServerSentEventSequence {
    serverSentEvents(from: body, maxEventSize: ServerSentEventParser.defaultMaxEventSize)
}

public func serverSentEvents(
    from body: AsyncThrowingStream<Data, Error>,
    maxEventSize: Int
) -> IncrementalServerSentEventSequence {
    IncrementalServerSentEventSequence(body: body, maxEventSize: maxEventSize, cancelBody: {})
}

/// Parses an HTTP response incrementally and cancels its body if an event exceeds the limit.
public func serverSentEvents(
    from response: AIHTTPStreamResponse,
    maxEventSize: Int = ServerSentEventParser.defaultMaxEventSize
) -> IncrementalServerSentEventSequence {
    IncrementalServerSentEventSequence(
        body: response.body,
        maxEventSize: maxEventSize,
        cancelBody: { response.cancelBody() }
    )
}

public struct IncrementalServerSentEventSequence: AsyncSequence {
    public typealias Element = ServerSentEvent

    let body: AsyncThrowingStream<Data, Error>
    let maxEventSize: Int
    let cancelBody: @Sendable () -> Void

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(
            bodyIterator: body.makeAsyncIterator(),
            parser: ServerSentEventParser(maxEventSize: maxEventSize),
            cancelBody: cancelBody
        )
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        var bodyIterator: AsyncThrowingStream<Data, Error>.AsyncIterator
        var parser: ServerSentEventParser
        let cancelBody: @Sendable () -> Void
        var pendingEvents: [ServerSentEvent] = []
        var pendingIndex = 0
        var reachedEnd = false

        public mutating func next() async throws -> ServerSentEvent? {
            while true {
                if pendingIndex < pendingEvents.count {
                    defer { pendingIndex += 1 }
                    return pendingEvents[pendingIndex]
                }
                pendingEvents.removeAll(keepingCapacity: true)
                pendingIndex = 0

                guard !reachedEnd else { return nil }
                if let chunk = try await bodyIterator.next() {
                    do {
                        pendingEvents = try parser.append(chunk)
                    } catch {
                        reachedEnd = true
                        cancelBody()
                        throw error
                    }
                } else {
                    reachedEnd = true
                    pendingEvents = try parser.finish()
                }
            }
        }
    }
}

public func bufferedHTTPResponse(
    from response: AIHTTPStreamResponse,
    request: AIHTTPRequest
) async throws -> AIHTTPResponse {
    let body = try await readResponseWithSizeLimit(
        response: response,
        url: request.url.absoluteString,
        maxBytes: request.maxResponseBytes ?? AIDefaultMaxDownloadSize
    )
    return AIHTTPResponse(
        statusCode: response.statusCode,
        headers: response.headers,
        body: body,
        url: request.url
    )
}

public func httpResponseHead(
    from response: AIHTTPStreamResponse,
    request: AIHTTPRequest
) -> AIHTTPResponse {
    AIHTTPResponse(
        statusCode: response.statusCode,
        headers: response.headers,
        url: request.url
    )
}
