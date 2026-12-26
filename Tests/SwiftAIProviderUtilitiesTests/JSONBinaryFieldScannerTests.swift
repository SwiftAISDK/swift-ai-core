import Foundation
import SwiftAIProvider
import SwiftAIProviderUtilities
import Testing

// packages/provider-utils/src/json-binary-field-scanner.test.ts
private let sizes = [1, 2, 3, 4, 5, 7, 8, 13, 64, 1021, 65_536]
private let paths = ["images[*]", "content[*].data.data"]
private struct RandomBytes {
    var state: UInt32
    mutating func next(_ bound: Int) -> Int {
        state ^= state << 13
        state ^= state >> 17
        state ^= state << 5
        return Int(UInt64(state) * UInt64(bound) >> 32)
    }
}

private func bytes(_ size: Int, seed: Int = 1) -> Data {
    var rng = RandomBytes(state: UInt32(seed))
    return Data((0..<size).map { _ in UInt8(rng.next(256)) })
}

private func scan(_ text: String, _ size: Int = 64, fields: [String] = paths, minimum: Int = 8) throws -> AIJSONBinaryFields {
    var scanner = try AIJSONBinaryFieldScanner(paths: fields, minimumBytes: minimum)
    let body = Data(text.utf8)
    for start in stride(from: 0, to: body.count, by: size) {
        var chunk = body.subdata(in: start..<min(body.count, start + size))
        scanner.push(chunk)
        chunk.resetBytes(in: chunk.indices)
    }
    return scanner.finish()
}

@Suite struct JSONBinaryFieldScannerTests {
    @Test func pathsAndDiagnostics() throws {
        _ = try AIJSONBinaryFieldScanner(paths: paths + ["a.b.c", "a[*][*]", "[*].data", "a-b_c.d9"])
        for path in ["", ".", "a.", ".a", "a..b", "a[0]", "a[*", "a[*]b", "a[*]bc", "a.b[*]c",
                     "$.images[*]", "images[*].", "a b", "ключ", "a\"b", "images[0]"] {
            #expect(throws: AIError.invalidArgument(argument: "experimental_binaryFields", message: "Invalid binary field path \"\(path)\"")) {
                try AIJSONBinaryFieldScanner(paths: [path])
            }
        }
    }

    @Test func bytesAndSkeleton() throws {
        let body = #"{"text":"héllo wörld — ✓ 日本語 😀","k":"ключ","a":"quote \" backslash \\ slash \/ nl \n","b":"{[,:]}"}"#
        for text in [body, "", "  \n ", #""just a string""#, #"{"a": [1, 2,, }"#, "{\n  \"a\" : 1 ,\n  \"b\" : [ 1 , 2 ]\n}\n"] {
            for size in sizes { #expect(try scan(text, size).text == text) }
        }
        for invalid in [[UInt8](arrayLiteral: 0xff, 0xfe, 120), [0xe2, 0x82]] {
            var scanner = try AIJSONBinaryFieldScanner(paths: paths)
            scanner.push(Data([0xef, 0xbb, 0xbf] + invalid))
            #expect(scanner.finish().text == String(decoding: invalid, as: UTF8.self))
        }
        let input = Data(#"{"a":"é\"{}","images":["QUJDRA=="]}"#.utf8)
        for i in 0...input.count {
            for j in i...input.count {
                var scanner = try AIJSONBinaryFieldScanner(paths: paths, minimumBytes: 4)
                scanner.push(input[..<i])
                scanner.push(input[i..<j])
                scanner.push(input[j...])
                let result = scanner.finish()
                #expect(Array(result.binaries.values) == [Data("ABCD".utf8)])
                #expect(try result.parsed() == .object(["a": .string("é\"{}"), "images": .array([.arrayBufferView(.uint8, Data("ABCD".utf8))])]))
            }
        }
    }

    @Test func paddingThresholdsAndSegmentBoundaries() throws {
        let boundaries = [4095, 8190, 16_380, 32_760, 65_520].flatMap { n in Array((n-2)...(n+2)) }
        for size in Array(8..<64) + boundaries + [300, 301, 100_001] {
            let data = bytes(size, seed: size)
            let body = #"{"images":["\#(data.base64EncodedString())"]}"#
            for step in size < 64 ? sizes : [65_536] {
                #expect(Array(try scan(body, step, minimum: size).binaries.values) == [data])
            }
            #expect(try scan(body, minimum: size + 1).text == body)
        }
        var scanner = try AIJSONBinaryFieldScanner(paths: paths)
        let small = bytes(65_535), large = bytes(65_536)
        scanner.push(Data(#"{"images":["\#(small.base64EncodedString())","\#(large.base64EncodedString())"]}"#.utf8))
        #expect(Array(scanner.finish().binaries.values) == [large])
    }

    @Test func nonCanonicalAndTruncated() throws {
        let literals = ["AB-_CDEFGHIJKLMNOP", "data:image/png;base64,QUJDREVGR0hJSktM", #"QUJD\/EZH"#, #"QUJD\u0045EZH"#,
            #"QUJDRU\"EZH"#, #"QUJDRU\\EZH"#, #"QUJDRUZH\nSUpL"#, "QUJDRUZH SUpL", "QUJDRUZH\nSUpL", "QUJDRUZH\tSUpL",
            "QUJDRUZHSUpLTA", "QUJDRUZHSUpLT", "QUJDRUZHSUpLTE1", "QUJDRUZHSUpLTQ=", "QUJDRUZHSUpLTQ===",
            "QUJDRUZHSUpLA===", "QUJD=UZHSUpLTE1O", "QU==RUZHSUpLTE1O", "QUJDRUZHSUpLTQ==A", "====",
            "QUJDRUZHSUpLTR==", "QUJDRUZHSUpLTE1P=", "QUJDRUZHSUpLTE1é", "QUJDRéZHSUpLTE1O", "QUJDRUZH\0SUpL", "QUJDRUZH\u{7f}SUpL"]
        for literal in literals {
            let body = #"{"images":["\#(literal)"],"after":1}"#
            for step in sizes {
                let result = try scan(body, step, minimum: 4)
                #expect(result.text == body)
                #expect(result.binaries.isEmpty)
            }
        }
        let prefix = #"{"images":[""# + bytes(80_001).base64EncodedString()
        for suffix in ["", "a", "00", "QQ=", #"é"]}"#, #"="]}"#] {
            let truncated = prefix + suffix
            #expect(try scan(truncated).text == truncated)
        }
        let mixed = try scan(#"{"images":["bad-","+/8=","===="]}"#, minimum: 2)
        #expect(Array(mixed.binaries.values) == [Data([251, 255])])
        #expect(throws: AIJSONParseError.self) { try scan(#"{"images":["QUJDRA=="],}"#, minimum: 4).parsed() }
    }

    @Test func pathsStructureAndPlaceholders() throws {
        let data = bytes(600), b64 = data.base64EncodedString()
        for text in [#"{"other":["@"]}"#, #"{"Images":["@"]}"#, #"{"imagesX":["@"]}"#, #"{"image":["@"]}"#,
             #"{"a":{"images":["@"]}}"#, #"{"images":[["@"]]}"#, #"{"images":{"a":"@"}}"#, #"{"images":"@"}"#,
             #"{"images":[{"a":"@"}]}"#, #"{"images":[],"x":"@"}"#, #"{"\u0069mages":["@"]}"#, #"{"imáges":["@"]}"#,
             #"{"content":[{"data":"@"},{"data":{"other":"@"}}]}"#, #"{"content[*].data.data":"@"}"#] {
            let body = text.replacingOccurrences(of: "@", with: b64)
            #expect(try scan(body, 5).text == body)
        }
        let root = try scan(#"[{"data":"\#(b64)"}]"#, fields: ["[*].data"])
        #expect(Array(root.binaries.values) == [data])
        let body = #"{"x\"[":{},"content":[{"data":{"data":"\#(b64)"}}],"a":{"b":"\#(b64)"},"images":["\#(b64)"],"images":["\#(b64)"]}"#
        let first = try scan(body, 1, fields: paths + ["a.b"])
        let second = try scan(body, 5, fields: (paths + ["a.b"]).reversed())
        #expect(Set(first.binaries.keys).union(second.binaries.keys).count == 8)
        #expect(try first.parsed() == second.parsed())
        let placeholder = try #require(first.binaries.keys.first)
        let original: JSONValue = ["__proto__": [.string(placeholder), "forged", .null, 1]]
        #expect(first.replacingPlaceholders(in: original) == .object(["__proto__": .array([.arrayBufferView(.uint8, data), .string("forged"), .null, .number(1)])]))
        #expect(original["__proto__"]?[0] == .string(placeholder))
        let depth = 50_000
        let deep = "{\"deep\":" + String(repeating: "[", count: depth) + body + String(repeating: "]", count: depth) + ",\"images\":[\"" + b64 + "\"]}"
        #expect(try scan(deep, 4096).binaries.count == 1)
        _ = try scan("]}]}" + body, 3)
    }
}

extension JSONBinaryFieldScannerTests {
    @Test func differentialAgainstCanonicalBase64() throws {
        // Matching-release generator seed 20260101, independent decode/re-encode oracle.
        struct Document: Decodable {
            let text: String
            let minimum, chunk: Int
            let expected: [String]
        }
        let url = try #require(Bundle.module.url(forResource: "scanner-documents", withExtension: "json"))
        let fixtures = try JSONDecoder().decode([Document].self, from: Data(contentsOf: url))
        #expect(fixtures.count == 600)
        for doc in fixtures {
            let result = try scan(doc.text, doc.chunk, minimum: doc.minimum)
            #expect(result.binaries.values.map { $0.base64EncodedString() }.sorted() == doc.expected.sorted())
            var restored = result.text
            for (key, data) in result.binaries {
                restored = restored.replacingOccurrences(of: key, with: data.base64EncodedString())
            }
            #expect(restored == doc.text)
            _ = try result.parsed()
        }
    }

    @Test func randomChunkBoundariesAreIndependent() throws {
        let a = bytes(300), b = bytes(301, seed: 2), c = bytes(302, seed: 3)
        let body = #"{"images":["\#(a.base64EncodedString())","x","\#(b.base64EncodedString())"],"content":[{"type":"file","data":{"type":"data","data":"\#(c.base64EncodedString())"}}],"noise":{"a":["é","\\\"","{"]}}"#
        let reference = try scan(body, body.utf8.count).parsed()
        let input = Data(body.utf8)
        var random = RandomBytes(state: 7)
        for _ in 0..<200 {
            var scanner = try AIJSONBinaryFieldScanner(paths: paths, minimumBytes: 8)
            var index = 0
            while index < input.count {
                let bound = random.next(10) < 8 ? 12 : 400
                let end = min(input.count, index + random.next(bound) + 1)
                scanner.push(input[index..<end])
                index = end
            }
            #expect(try scanner.finish().parsed() == reference)
        }
    }
}
