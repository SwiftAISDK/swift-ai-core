import Foundation
import Testing
@testable import SwiftAI

// ai 7.1.5, tool-fingerprint.test.ts and canonical-hash.test.ts.
// Swift tool descriptions are UTF-8 strings, so dynamic JS descriptions do
// not enter the fingerprint. The separately configured executor is excluded.
@Test func toolFingerprintKeepsStableBytesForEquivalentDefinitions() throws {
    let schema: JSONValue = ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]]
    func fingerprint(_ description: String, title: String? = "Web search", parameters: JSONValue? = nil) throws -> String {
        let tool = AITool(name: "search", description: description, parameters: parameters ?? schema, title: title) { _ in .null }
        return try #require(fingerprintTools(["search": tool])["search"])
    }
    let before = try fingerprint("Search the web")
    #expect(before == "f9pLRRqaoZAx-JZ6Cnni1tspZTjSRnjPZhPayJQCmcI")
    #expect(try fingerprint("Search the web") == before)
    #expect(try fingerprint("Search the web", title: nil) == "WXSa9X3t42MDtVb1Z4wD_g-o96P5kNNZqbkx3aJg75c")
    #expect(try fingerprint("Search documents from two sources") != before)
    #expect(try fingerprint("Search the web", title: "Search and summarize") != before)
    #expect(try fingerprint("Search the web", parameters: [
        "type": "object", "properties": ["query": ["type": "string"], "mode": ["type": "string"]], "required": ["query"]
    ]) != before)
    let alternateExecutor = AITool(name: "search", description: "Search the web", parameters: schema, title: "Web search") { _ in "result" }
    #expect(fingerprintTools(["search": alternateExecutor])["search"] == before)
}

@Test func toolFingerprintReportsAddedRemovedAndChangedKeys() {
    let baseline = ["a": "h1", "b": "h2", "c": "h3"]
    let current = ["a": "h1", "b": "CHANGED", "d": "h4"]
    let change = detectToolDrift(current: current, baseline: baseline)
    #expect(change.added == ["d"] && change.removed == ["c"] && change.changed == ["b"])
    let identity = detectToolDrift(current: baseline, baseline: baseline)
    #expect(identity.added.isEmpty && identity.removed.isEmpty && identity.changed.isEmpty)
    let ownNames = detectToolDrift(current: ["constructor": "h1", "toString": "h1"], baseline: ["constructor": "h2"])
    #expect(ownNames.added == ["toString"] && ownNames.removed.isEmpty && ownNames.changed == ["constructor"])
}

@Test func toolFingerprintCanonicalizesNestedObjectsAndNullPositions() {
    #expect(canonicalJSON(["a": 1, "b": 2]) == canonicalJSON(["b": 2, "a": 1]))
    #expect(canonicalJSON(["b": ["y": 1, "x": 2], "a": [3, ["d": 1, "c": 2]]]) == #"{"a":[3,{"c":2,"d":1}],"b":{"x":2,"y":1}}"#)
    #expect(canonicalJSON(.null) == "null")
    #expect(canonicalJSON("x") == #""x""#)
    #expect(canonicalJSON(42) == "42")
    #expect(canonicalJSON([]) == "[]")
    #expect(canonicalJSON([.null]) == "[null]")
    #expect(canonicalJSON(["values": [.null]]) == #"{"values":[null]}"#)
}

// provider-utils/uint8-utils.test.ts. Native bytes are Foundation Data.
@Test func toolFingerprintBase64EncodesAndDecodesReleaseByteInputs() {
    let hello = Data([72, 101, 108, 108, 111])
    #expect(hello.base64EncodedString() == "SGVsbG8=")
    #expect(canonicalBase64URLData("SGVsbG8=") == hello)
    let slice = Data([0, 72, 101, 108, 108, 111, 0])[1..<6]
    #expect(slice.base64EncodedString() == "SGVsbG8=")
    #expect(Data().base64EncodedString() == "")
    #expect(canonicalBase64URLData("") == Data())
    #expect(canonicalBase64URLData("-_8=") == Data([251, 255]))
    #expect(canonicalBase64URLData("SGVs*G8=") == nil)
    for count in [256, 100_000] {
        let bytes = Data((0..<count).map { UInt8($0 % 256) })
        #expect(canonicalBase64URLData(bytes.base64EncodedString()) == bytes)
    }
}
