import Foundation
import SwiftAIProvider

/// A JSON skeleton and the bytes removed from its selected string values.
public struct AIJSONBinaryFields: Sendable {
    public let text: String
    public let binaries: [String: Data]

    public func replacingPlaceholders(in value: JSONValue) -> AISerializableValue {
        switch value {
        case .string(let string):
            if let data = binaries[string] { return .arrayBufferView(.uint8, data) }
            return .string(string)
        case .number(let number): return .number(number)
        case .bool(let flag): return .bool(flag)
        case .null: return .null
        case .array(let items): return .array(items.map(replacingPlaceholders))
        case .object(let object): return .object(object.mapValues(replacingPlaceholders))
        }
    }

    public func parsed() throws -> AISerializableValue {
        replacingPlaceholders(in: try secureJSONParse(text))
    }
}

/// Extracts canonical base64 as bytes while reading JSON. Validation of the
/// JSON structure remains the parser's responsibility, including on truncation.
public struct AIJSONBinaryFieldScanner: Sendable {
    private struct Node: Sendable {
        var keys: [String: Int] = [:]
        var item: Int?
        var terminal = false
    }

    private struct Frame: Sendable {
        let object: Int?
        var next: Int?
        var wantsKey: Bool
    }

    private enum Mode { case outside, key, string, blob }
    private let minimumBytes: Int
    private var nodes = [Node()]
    private var stack: [Frame] = []
    private var skipped = 0
    private var mode = Mode.outside
    private var escaped = false
    private var keyStart = 0
    private var skeleton = Data()
    private var binaries: [String: Data] = [:]
    private var decoded = Data()
    private var group: [UInt8] = []
    private var padded = false

    public init(paths: [String], minimumBytes: Int = 64 * 1024) throws {
        self.minimumBytes = minimumBytes
        for path in paths {
            guard path.range(of: #"\A(?:[A-Za-z0-9_-]+|\[\*])(?:\.[A-Za-z0-9_-]+|\[\*])*\z"#,
                             options: .regularExpression) != nil else {
                throw AIError.invalidArgument(argument: "experimental_binaryFields", message: "Invalid binary field path \"\(path)\"")
            }
            var node = 0
            for segment in path.replacingOccurrences(of: "[*]", with: ".*").split(separator: ".") {
                let key = String(segment)
                let existing = key == "*" ? nodes[node].item : nodes[node].keys[key]
                if let existing { node = existing; continue }
                let next = nodes.count
                if key == "*" { nodes[node].item = next } else { nodes[node].keys[key] = next }
                nodes.append(Node())
                node = next
            }
            nodes[node].terminal = true
        }
    }

    public mutating func push(_ chunk: Data) {
        for byte in chunk {
            if mode == .blob {
                if byte == 34 {
                    if group.isEmpty && decoded.count >= minimumBytes {
                        let token = "[binary data: \(decoded.count) bytes; ref \(UUID().uuidString)]"
                        binaries[token] = decoded
                        skeleton.append(contentsOf: token.utf8)
                    } else { restore() }
                    decoded = Data()
                    group.removeAll(keepingCapacity: true)
                    padded = false
                    skeleton.append(byte)
                    mode = .outside
                    continue
                }
                if accept(byte) { continue }
                restore()
                decoded = Data()
                group.removeAll(keepingCapacity: true)
                padded = false
                mode = .string
                // The offending byte has not been consumed. In particular,
                // a backslash must still escape the next quote in the string.
            }
            skeleton.append(byte)
            if mode != .outside {
                if escaped { escaped = false; continue }
                if byte == 92 { escaped = true; continue }
                guard byte == 34 else { continue }
                if mode == .key {
                    let index = stack.count - 1
                    if let object = stack[index].object {
                        let key = String(decoding: skeleton[keyStart..<(skeleton.count - 1)], as: UTF8.self)
                        stack[index].next = nodes[object].keys[key]
                        stack[index].wantsKey = false
                    }
                }
                mode = .outside
                continue
            }
            let next: Int? = stack.isEmpty ? 0 : stack.last?.next
            switch byte {
            case 34:
                if skipped > 0 { mode = .string }
                else if stack.last?.wantsKey == true { mode = .key; keyStart = skeleton.count }
                else if let next, nodes[next].terminal { mode = .blob }
                else { mode = .string }
            case 123, 91:
                if skipped > 0 { skipped += 1; continue }
                guard let next else { skipped = 1; continue }
                let object = byte == 123
                stack.append(Frame(object: object ? next : nil, next: object ? nil : nodes[next].item, wantsKey: object))
            case 125, 93:
                if skipped > 0 { skipped -= 1 } else { _ = stack.popLast() }
            case 44:
                if skipped == 0, stack.last?.object != nil { stack[stack.count - 1].wantsKey = true }
            default: break
            }
        }
    }

    private static let alphabet: [UInt8] = {
        var table = [UInt8](repeating: 255, count: 256)
        for (n, byte) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() {
            table[Int(byte)] = UInt8(n)
        }
        return table
    }()

    private mutating func accept(_ byte: UInt8) -> Bool {
        guard !padded, byte == 61 || Self.alphabet[Int(byte)] != 255 else { return false }
        if group.count < 3 { group.append(byte); return true }
        let a = Self.alphabet[Int(group[0])], b = Self.alphabet[Int(group[1])]
        let c = Self.alphabet[Int(group[2])], d = Self.alphabet[Int(byte)]
        guard a < 64, b < 64 else { return false }
        if c == 255 {
            guard d == 255, b & 15 == 0 else { return false }
        } else if d == 255 && c & 3 != 0 { return false }
        decoded.append(a << 2 | b >> 4)
        if c < 64 { decoded.append(b << 4 | c >> 2) }
        if d < 64 { decoded.append(c << 6 | d) }
        padded = d == 255
        group.removeAll(keepingCapacity: true)
        return true
    }

    private mutating func restore() {
        skeleton.append(decoded.base64EncodedData())
        skeleton.append(contentsOf: group)
    }

    public consuming func finish() -> AIJSONBinaryFields {
        if mode == .blob { restore() }
        return .init(text: String(decoding: skeleton.dropFirst(skeleton.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0), as: UTF8.self), binaries: binaries)
    }
}
