import Foundation
import Testing
import SwiftAIProvider
import SwiftAIProviderUtilities

@Test func serializableValueRoundTripsTaggedValuesThroughJSONText() throws {
    let tag = "__ai_sdk_serializable_value__"
    let value = AISerializableValue.object([
        "undefined": .undefined, "bigint": .bigInt("12345678901234567890"),
        "nan": .number(.nan), "positiveInfinity": .number(.infinity), "negativeInfinity": .number(-.infinity),
        "negativeZero": .number(-0.0), "date": .date(milliseconds: 1_735_787_045_000),
        "invalidDate": .date(milliseconds: nil), "regexp": .regexp(source: "test", flags: "gi", lastIndex: 2),
        "url": .url(try #require(URL(string: "https://example.com/path?query=value"))),
        "urlSearchParams": .urlSearchParams("query=value&query=other"),
        "arrayBuffer": .arrayBuffer(Data([5, 6, 7])),
        "uint16Array": .arrayBufferView(.uint16, Data([8, 0, 9, 0])),
        "dataView": .arrayBufferView(.dataView, Data([1, 2, 3, 4])[1..<3]),
        "map": .map([.init(.string("key"), .set([.undefined, .bigInt("10")]))]),
        "set": .set([.number(1), .string("value")]),
        "literalTag": .object([tag: .string("undefined"), "value": .string("ordinary object")]),
        "nullPrototype": .object(["value": .string("value")], nullPrototype: true)
    ])
    let wire = try jsonEncodeSerializableValue(value)
    #expect(wire["negativeZero"] == [tag: "number", "value": "-0"])
    #expect(wire["uint16Array"] == [tag: "array-buffer-view", "value": ["name": "Uint16Array", "data": "CAAJAA=="]])
    #expect(wire["dataView"] == [tag: "array-buffer-view", "value": ["name": "DataView", "data": "AgM="]])
    #expect(wire["literalTag"]?[tag] == "object")
    #expect(wire["nullPrototype"]?["value"]?["nullPrototype"] == true)
    let json = try JSONEncoder().encode(wire)
    let restored = try jsonDecodeSerializableValue(JSONDecoder().decode(JSONValue.self, from: json))
    #expect(restored == value)
    guard case .object(let fields, _) = restored, case .number(let zero) = fields["negativeZero"],
          case .arrayBufferView(.dataView, let bytes) = fields["dataView"] else {
        Issue.record("Missing restored data view or signed zero")
        return
    }
    #expect(zero.sign == .minus)
    #expect(bytes.startIndex == 0)
    #expect(bytes == Data([2, 3]))
}

@Test func serializableValueClonesNestedBytesAndCollectionsIndependently() throws {
    let bytes = AISerializableValue.arrayBufferView(.uint8, Data([1, 2, 3]))
    let map = AISerializableValue.map([.init(.string("key"), .set([.number(1)]))])
    let original = AISerializableValue.object(["bytes": bytes, "map": map])
    guard case .object(var copy, _) = cloneSerializableValue(original),
          case .arrayBufferView(.uint8, var data) = copy["bytes"],
          case .map(var entries) = copy["map"], case .set(var values) = entries[0].value else {
        Issue.record("Missing cloned contents")
        return
    }
    data[0] = 9
    values.append(.number(2))
    entries[0].value = .set(values)
    copy["bytes"] = .arrayBufferView(.uint8, data)
    copy["map"] = .map(entries)
    #expect(AISerializableValue.object(copy) != original)
    #expect(original == .object(["bytes": .arrayBufferView(.uint8, Data([1, 2, 3])),
                                "map": .map([.init(.string("key"), .set([.number(1)]))])]))
}

@Test func serializableValueRejectsMalformedTagsAndUnalignedViews() throws {
    let tag = "__ai_sdk_serializable_value__"
    for invalid: JSONValue in [[tag: "unknown"], [tag: "map", "value": [["key"]]],
        [tag: "object", "value": ["nullPrototype": true, "entries": [[false, 1]]]],
        [tag: "bigint", "value": "1.5"], [tag: "array-buffer-view", "value": ["name": "Uint16Array", "data": "AQ=="]]] {
        #expect(throws: AITypeValidationError.self) { try jsonDecodeSerializableValue(invalid) }
    }
    #expect(throws: AIError.self) { try jsonEncodeSerializableValue(.arrayBufferView(.uint16, Data([1]))) }
}
