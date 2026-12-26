import Foundation
import SwiftAIProvider

private let serializableTag = "__ai_sdk_serializable_value__"

/// Convert an SDK value to the tagged JSON wire representation.
public func jsonEncodeSerializableValue(_ value: AISerializableValue) throws -> JSONValue {
    guard value.isValid else {
        throw AIError.invalidArgument(argument: "value", message: "Invalid serializable value.")
    }
    return encodeValue(value)
}

/// Restore the typed tree from tagged JSON, rejecting malformed payloads.
public func jsonDecodeSerializableValue(_ value: JSONValue) throws -> AISerializableValue {
    let decoded = try decodeValue(value)
    guard decoded.isValid else { throw invalidPayload }
    return decoded
}

/// Swift collections and Data use copy-on-write, including nested values.
public func cloneSerializableValue(_ value: AISerializableValue) -> AISerializableValue {
    value
}

private var invalidPayload: AITypeValidationError {
    AITypeValidationError(path: "$", message: "Invalid serialized value.")
}

private func tagged(_ type: String, _ value: JSONValue? = nil) -> JSONValue {
    .object([serializableTag: .string(type), "value": value])
}

private func encodeValue(_ value: AISerializableValue) -> JSONValue {
    switch value {
    case .null: return .null
    case .undefined: return tagged("undefined")
    case .string(let text): return .string(text)
    case .bool(let flag): return .bool(flag)
    case .number(let number):
        if number.isNaN { return tagged("number", "NaN") }
        if number == .infinity { return tagged("number", "Infinity") }
        if number == -.infinity { return tagged("number", "-Infinity") }
        if number == 0 && number.sign == .minus { return tagged("number", "-0") }
        return .number(number)
    case .bigInt(let digits): return tagged("bigint", .string(digits))
    case .date(let milliseconds): return tagged("date", milliseconds.map { .number(Double($0)) } ?? .null)
    case .regexp(let source, let flags, let index):
        return tagged("regexp", ["source": .string(source), "flags": .string(flags), "lastIndex": .number(Double(index))])
    case .url(let url): return tagged("url", .string(url.absoluteString))
    case .urlSearchParams(let query): return tagged("url-search-params", .string(query))
    case .arrayBuffer(let bytes): return tagged("array-buffer", .string(bytes.base64EncodedString()))
    case .arrayBufferView(let view, let bytes):
        return tagged("array-buffer-view", ["name": .string(view.rawValue), "data": .string(bytes.base64EncodedString())])
    case .array(let values): return .array(values.map(encodeValue))
    case .set(let values): return tagged("set", .array(values.map(encodeValue)))
    case .map(let entries):
        return tagged("map", .array(entries.map { [encodeValue($0.key), encodeValue($0.value)] }))
    case .object(let fields, let nullPrototype):
        if nullPrototype || fields[serializableTag] != nil {
            let entries = fields.sorted { $0.key < $1.key }.map { JSONValue.array([.string($0.key), encodeValue($0.value)]) }
            return tagged("object", ["nullPrototype": .bool(nullPrototype), "entries": .array(entries)])
        }
        return .object(fields.mapValues(encodeValue))
    }
}

private func decodeValue(_ value: JSONValue) throws -> AISerializableValue {
    switch value {
    case .null: return .null
    case .string(let text): return .string(text)
    case .bool(let flag): return .bool(flag)
    case .number(let number): return .number(number)
    case .array(let values): return .array(try values.map(decodeValue))
    case .object(let fields):
        guard let tag = fields[serializableTag] else { return .object(try fields.mapValues(decodeValue)) }
        guard let type = tag.stringValue else { throw invalidPayload }
        return try decodeTagged(type, fields["value"])
    }
}

private func decodeTagged(_ type: String, _ value: JSONValue?) throws -> AISerializableValue {
    if type == "undefined" { return .undefined }
    guard let value else { throw invalidPayload }
    switch type {
    case "bigint":
        if let digits = value.stringValue { return .bigInt(digits) }
    case "number":
        switch value.stringValue {
        case "NaN": return .number(.nan)
        case "Infinity": return .number(.infinity)
        case "-Infinity": return .number(-.infinity)
        case "-0": return .number(-0.0)
        default: break
        }
    case "date":
        if value == .null { return .date(milliseconds: nil) }
        if let number = value.doubleValue, let milliseconds = Int64(exactly: number) {
            return .date(milliseconds: milliseconds)
        }
    case "regexp":
        if let source = value["source"]?.stringValue, let flags = value["flags"]?.stringValue,
           let index = value["lastIndex"]?.doubleValue.flatMap({ Int(exactly: $0) }) {
            return .regexp(source: source, flags: flags, lastIndex: index)
        }
    case "url":
        if let text = value.stringValue, let url = URL(string: text) { return .url(url) }
    case "url-search-params":
        if let query = value.stringValue { return .urlSearchParams(query) }
    case "array-buffer":
        if let text = value.stringValue, let bytes = Data(base64Encoded: text) { return .arrayBuffer(bytes) }
    case "array-buffer-view":
        if let name = value["name"]?.stringValue, let view = AISerializableValue.View(rawValue: name),
           let text = value["data"]?.stringValue, let bytes = Data(base64Encoded: text) {
            return .arrayBufferView(view, bytes)
        }
    case "map":
        if let entries = value.arrayValue {
            return .map(try entries.map { entry in
                guard let fields = entry.arrayValue, fields.count == 2 else { throw invalidPayload }
                return .init(try decodeValue(fields[0]), try decodeValue(fields[1]))
            })
        }
    case "set":
        if let values = value.arrayValue { return .set(try values.map(decodeValue)) }
    case "object":
        if let nullPrototype = value["nullPrototype"]?.boolValue, let entries = value["entries"]?.arrayValue {
            var fields: [String: AISerializableValue] = [:]
            for entry in entries {
                guard let pair = entry.arrayValue, pair.count == 2, let key = pair[0].stringValue else { throw invalidPayload }
                fields[key] = try decodeValue(pair[1])
            }
            return .object(fields, nullPrototype: nullPrototype)
        }
    default: break
    }
    throw invalidPayload
}
