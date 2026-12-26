import Foundation

/// A finite value tree for SDK persistence. Unlike JSONValue, this can store
/// undefined, non-finite numbers and binary views without losing their type.
public enum AISerializableValue: Sendable, Equatable {
    public enum View: String, Sendable, CaseIterable {
        case dataView = "DataView"
        case int8 = "Int8Array"
        case uint8 = "Uint8Array"
        case uint8Clamped = "Uint8ClampedArray"
        case int16 = "Int16Array"
        case uint16 = "Uint16Array"
        case int32 = "Int32Array"
        case uint32 = "Uint32Array"
        case float32 = "Float32Array"
        case float64 = "Float64Array"
        case bigInt64 = "BigInt64Array"
        case bigUInt64 = "BigUint64Array"

        public var elementSize: Int {
            switch self {
            case .dataView, .int8, .uint8, .uint8Clamped: 1
            case .int16, .uint16: 2
            case .int32, .uint32, .float32: 4
            case .float64, .bigInt64, .bigUInt64: 8
            }
        }
    }

    public struct Entry: Sendable, Equatable {
        public var key: AISerializableValue
        public var value: AISerializableValue

        public init(_ key: AISerializableValue, _ value: AISerializableValue) {
            self.key = key
            self.value = value
        }
    }

    case null
    case undefined
    case string(String)
    case bool(Bool)
    case number(Double)
    /// A signed decimal integer with arbitrary precision.
    case bigInt(String)
    /// Epoch milliseconds. Nil represents an invalid date.
    case date(milliseconds: Int64?)
    case regexp(source: String, flags: String, lastIndex: Int)
    case url(URL)
    case urlSearchParams(String)
    case arrayBuffer(Data)
    /// The bytes in the view only, starting at offset zero.
    case arrayBufferView(View, Data)
    case array([AISerializableValue])
    case object([String: AISerializableValue], nullPrototype: Bool = false)
    case map([Entry])
    case set([AISerializableValue])

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null), (.undefined, .undefined): true
        case let (.number(a), .number(b)): a.bitPattern == b.bitPattern || (a.isNaN && b.isNaN)
        case let (.string(a), .string(b)), let (.bigInt(a), .bigInt(b)), let (.urlSearchParams(a), .urlSearchParams(b)): a == b
        case let (.bool(a), .bool(b)): a == b
        case let (.date(a), .date(b)): a == b
        case let (.regexp(a, b, c), .regexp(x, y, z)): a == x && b == y && c == z
        case let (.url(a), .url(b)): a == b
        case let (.arrayBuffer(a), .arrayBuffer(b)): a == b
        case let (.arrayBufferView(a, b), .arrayBufferView(x, y)): a == x && b == y
        case let (.array(a), .array(b)), let (.set(a), .set(b)): a == b
        case let (.map(a), .map(b)): a == b
        case let (.object(a, b), .object(x, y)): a == x && b == y
        default: false
        }
    }

    package var isValid: Bool {
        switch self {
        case .bigInt(let value):
            let digits = value.first == "-" ? value.dropFirst() : value[...]
            return !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
        case .date(let milliseconds):
            return milliseconds.map { (-8_640_000_000_000_000...8_640_000_000_000_000).contains($0) } ?? true
        case .url(let url): return url.scheme != nil
        case .arrayBufferView(let view, let bytes): return bytes.count.isMultiple(of: view.elementSize)
        case .array(let values), .set(let values): return values.allSatisfy(\.isValid)
        case .map(let entries): return entries.allSatisfy { $0.key.isValid && $0.value.isValid }
        case .object(let fields, _): return fields.values.allSatisfy(\.isValid)
        default: return true
        }
    }
}

/// Recognizes SDK trees and native values without invoking a custom encoder.
/// Swift collections use value semantics. Reference containers and arbitrary
/// class instances are rejected before traversing their contents.
public func isSerializableValue(_ value: Any?) -> Bool {
    guard let value else { return true }
    if let tree = value as? AISerializableValue { return tree.isValid }
    if type(of: value) is AnyClass { return value is NSNull || value is NSRegularExpression }
    switch value {
    case is JSONValue, is String, is Bool, is Int, is Int8, is Int16, is Int32, is Int64,
         is UInt, is UInt8, is UInt16, is UInt32, is UInt64, is Double, is Float,
         is Date, is URL, is Data, is URLComponents:
        return true
    case let collection as SerializableCollection: return collection.hasSerializableElements
    default: return false
    }
}

private protocol SerializableCollection {
    var hasSerializableElements: Bool { get }
}

extension Optional: SerializableCollection {
    fileprivate var hasSerializableElements: Bool {
        switch self {
        case .none: true
        case .some(let value): isSerializableValue(value)
        }
    }
}

extension Array: SerializableCollection {
    fileprivate var hasSerializableElements: Bool { allSatisfy { isSerializableValue($0) } }
}

extension Set: SerializableCollection {
    fileprivate var hasSerializableElements: Bool { allSatisfy { isSerializableValue($0) } }
}

extension Dictionary: SerializableCollection {
    fileprivate var hasSerializableElements: Bool {
        allSatisfy { isSerializableValue($0.key) && isSerializableValue($0.value) }
    }
}
