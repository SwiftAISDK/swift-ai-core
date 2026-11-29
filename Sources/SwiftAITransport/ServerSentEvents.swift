import Foundation
import SwiftAIProvider


public struct ServerSentEvent: Equatable, Sendable {
    public init(event: String? = nil, id: String? = nil, data: String) {
        self.event = event; self.id = id; self.data = data
    }
    public var event: String?
    public var id: String?
    public var data: String
}

/// An SSE frame exceeded the configured UTF-8 byte limit.
public struct AIServerSentEventSizeError: Error, Equatable, Sendable {
    public var maxEventSize: Int

    public init(maxEventSize: Int) { self.maxEventSize = maxEventSize }
}

public struct ServerSentEventParser {
    public static let defaultMaxEventSize = 64 * 1024 * 1024

    private let maxEventSize: Int
    private var line = Data()
    private var previousByteWasCarriageReturn = false
    private var isFirstLine = true
    private var eventName: String?
    private var eventNameByteCount = 0
    private var eventID: String?
    private var eventIDByteCount = 0
    private var dataLines: [String] = []
    private var dataByteCount = 0

    public init() { self.init(maxEventSize: Self.defaultMaxEventSize) }

    /// Limits buffered SSE data and metadata in UTF-8 bytes. Unfinished fields
    /// count their wire prefix until the line arrives. The limit resets per event.
    public init(maxEventSize: Int) { self.maxEventSize = maxEventSize }

    public mutating func append(_ data: Data) throws -> [ServerSentEvent] {
        guard maxEventSize >= 0 else {
            throw AIServerSentEventSizeError(maxEventSize: maxEventSize)
        }
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var events: [ServerSentEvent] = []
            var start = data.startIndex
            for (offset, byte) in bytes.enumerated() where byte == 0x0A || byte == 0x0D {
                let end = data.startIndex + offset
                if previousByteWasCarriageReturn && start == end && byte == 0x0A {
                    previousByteWasCarriageReturn = false
                    start = end + 1
                    continue
                }
                // Allow the syntax of a complete field outside its payload budget.
                // Limit before copying the slice, even if one network chunk holds it all.
                let fieldPrefixSize = isFirstLine ? 10 : 7  // "event: " and a possible UTF-8 BOM.
                let lineLimit = maxEventSize > Int.max - fieldPrefixSize ? Int.max : maxEventSize + fieldPrefixSize
                try appendLineFragment(data[start..<end], limit: lineLimit)
                try processCurrentLine(into: &events)
                previousByteWasCarriageReturn = byte == 0x0D
                start = end + 1
            }
            if start < data.endIndex {
                previousByteWasCarriageReturn = false
                try appendLineFragment(data[start...], limit: remainingByteCount)
            }
            return events
        }
    }

    private var remainingByteCount: Int {
        maxEventSize - dataByteCount - eventNameByteCount - eventIDByteCount
    }

    private mutating func appendLineFragment(_ fragment: Data, limit: Int) throws {
        guard line.count <= limit, fragment.count <= limit - line.count else {
            throw AIServerSentEventSizeError(maxEventSize: maxEventSize)
        }
        line.append(fragment)
    }

    public mutating func finish() throws -> [ServerSentEvent] {
        line.removeAll(keepingCapacity: false)
        previousByteWasCarriageReturn = false
        isFirstLine = true
        resetEvent()
        return []
    }

    private mutating func processCurrentLine(into events: inout [ServerSentEvent]) throws {
        if isFirstLine {
            isFirstLine = false
            if line.starts(with: [0xEF, 0xBB, 0xBF]) {
                line.removeFirst(3)
            }
        }

        defer { line.removeAll(keepingCapacity: true) }
        guard !line.isEmpty else {
            dispatchEvent(into: &events)
            return
        }

        if line.first == 0x3A {
            return
        }

        let separator = line.firstIndex(of: 0x3A)
        let fieldBytes: Data
        let valueBytes: Data
        if let separator {
            fieldBytes = line[..<separator]
            var valueStart = line.index(after: separator)
            if valueStart < line.endIndex, line[valueStart] == 0x20 {
                valueStart = line.index(after: valueStart)
            }
            valueBytes = line[valueStart...]
        } else {
            fieldBytes = line
            valueBytes = Data()
        }

        let field = String(decoding: fieldBytes, as: UTF8.self)
        switch field {
        case "event":
            guard valueBytes.count <= remainingByteCount + eventNameByteCount else {
                throw AIServerSentEventSizeError(maxEventSize: maxEventSize)
            }
            let value = String(decoding: valueBytes, as: UTF8.self)
            eventName = value.isEmpty ? nil : value
            eventNameByteCount = valueBytes.count
        case "data":
            let separatorBytes = dataLines.isEmpty ? 0 : 1
            let remaining = remainingByteCount
            guard separatorBytes <= remaining, valueBytes.count <= remaining - separatorBytes else {
                throw AIServerSentEventSizeError(maxEventSize: maxEventSize)
            }
            dataByteCount += valueBytes.count + separatorBytes
            dataLines.append(String(decoding: valueBytes, as: UTF8.self))
        case "id":
            if !valueBytes.contains(0) {
                guard valueBytes.count <= remainingByteCount + eventIDByteCount else {
                    throw AIServerSentEventSizeError(maxEventSize: maxEventSize)
                }
                eventID = String(decoding: valueBytes, as: UTF8.self)
                eventIDByteCount = valueBytes.count
            }
        case "retry":
            break
        default:
            break
        }
    }

    private mutating func dispatchEvent(into events: inout [ServerSentEvent]) {
        if !dataLines.isEmpty {
            events.append(ServerSentEvent(
                event: eventName,
                id: eventID,
                data: dataLines.joined(separator: "\n")
            ))
        }
        resetEvent()
    }

    private mutating func resetEvent() {
        eventName = nil
        eventNameByteCount = 0
        eventID = nil
        eventIDByteCount = 0
        dataLines.removeAll(keepingCapacity: true)
        dataByteCount = 0
    }
}

public func parseServerSentEvents(_ data: Data) -> [ServerSentEvent] {
    // This legacy nonthrowing helper accepts an already buffered response.
    var parser = ServerSentEventParser(maxEventSize: .max)
    var events = (try? parser.append(data)) ?? []
    events.append(contentsOf: (try? parser.finish()) ?? [])
    return events
}
