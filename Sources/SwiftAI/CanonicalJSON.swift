import Foundation
import SwiftAIProvider

/// A stable JSON representation for content fingerprints and approval signatures.
public func canonicalJSON(_ value: JSONValue) -> String {
    switch value {
    case let .string(string):
        return canonicalJSONStringLiteral(string)
    case let .number(number):
        return canonicalJSONNumber(number)
    case let .bool(bool):
        return bool ? "true" : "false"
    case let .array(array):
        return "[\(array.map(canonicalJSON).joined(separator: ","))]"
    case let .object(object):
        let entries = object.keys.sorted {
            $0.utf16.lexicographicallyPrecedes($1.utf16)
        }.map { key in
            "\(canonicalJSONStringLiteral(key)):\(canonicalJSON(object[key] ?? .null))"
        }
        return "{\(entries.joined(separator: ","))}"
    case .null:
        return "null"
    }
}

private func canonicalJSONNumber(_ number: Double) -> String {
    guard number.isFinite else {
        return "null"
    }
    guard number != 0 else {
        return "0"
    }

    let isNegative = number < 0
    let components = String(abs(number)).split(
        separator: "e",
        maxSplits: 1,
        omittingEmptySubsequences: false
    )
    let mantissa = components[0]
    let exponent = components.count == 2 ? Int(components[1]) ?? 0 : 0
    let decimalOffset = mantissa.firstIndex(of: ".").map {
        mantissa.distance(from: mantissa.startIndex, to: $0)
    } ?? mantissa.count

    var digits = String(mantissa.filter { $0 != "." })
    let leadingZeroCount = digits.prefix(while: { $0 == "0" }).count
    digits.removeFirst(leadingZeroCount)
    let decimalPosition = decimalOffset + exponent - leadingZeroCount

    while digits.last == "0" {
        digits.removeLast()
    }
    guard !digits.isEmpty else {
        return "0"
    }

    let unsigned: String
    // Match ECMAScript Number::toString, which JSON.stringify uses:
    // fixed notation from 1e-6 through values below 1e21, scientific otherwise.
    if decimalPosition > 0, decimalPosition <= 21 {
        if decimalPosition >= digits.count {
            unsigned = digits + String(repeating: "0", count: decimalPosition - digits.count)
        } else {
            let splitIndex = digits.index(digits.startIndex, offsetBy: decimalPosition)
            unsigned = "\(digits[..<splitIndex]).\(digits[splitIndex...])"
        }
    } else if decimalPosition <= 0, decimalPosition > -6 {
        unsigned = "0." + String(repeating: "0", count: -decimalPosition) + digits
    } else {
        let exponent = decimalPosition - 1
        let significand: String
        if digits.count == 1 {
            significand = digits
        } else {
            significand = "\(digits.first!).\(digits.dropFirst())"
        }
        unsigned = "\(significand)e\(exponent >= 0 ? "+" : "")\(exponent)"
    }

    return isNegative ? "-\(unsigned)" : unsigned
}

func canonicalJSONStringLiteral(_ value: String) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let string = String(data: data, encoding: .utf8) else {
        return "\"\(value)\""
    }
    return string.replacingOccurrences(of: "\\/", with: "/")
}

func canonicalBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func canonicalBase64URLData(_ string: String) -> Data? {
    var base64 = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - base64.count % 4) % 4
    base64.append(String(repeating: "=", count: padding))
    return Data(base64Encoded: base64)
}
