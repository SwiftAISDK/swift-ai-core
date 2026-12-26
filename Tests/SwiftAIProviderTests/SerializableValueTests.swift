import Foundation
import Testing
import SwiftAIProvider

@Test func serializableValueRecognizesSupportedPrimitivesAndCollections() throws {
    let values: [Any?] = [
        nil, AISerializableValue.undefined, "", "value", false, true, 0, -0.0, Double.nan,
        Double.infinity, -Double.infinity, AISerializableValue.bigInt("10"), Date(timeIntervalSince1970: 0),
        AISerializableValue.date(milliseconds: nil), try NSRegularExpression(pattern: "value", options: [.caseInsensitive]),
        URL(string: "https://example.com")!, URLComponents(string: "?key=value")!, Data(count: 4),
        [String](), [String: Int](), AISerializableValue.object(["value": .undefined], nullPrototype: true),
        ["nested": [AISerializableValue.date(milliseconds: 0), .undefined, .object(["value": .bigInt("10")])]],
        [Date(timeIntervalSince1970: 0): Set([1, 2])],
        AISerializableValue.set([.map([.init(.string("key"), .array([.undefined, .bigInt("10")]))])])
    ]
    for value in values { #expect(isSerializableValue(value)) }
    for view in AISerializableValue.View.allCases {
        #expect(isSerializableValue(AISerializableValue.arrayBufferView(view, Data(count: view.elementSize))))
    }
    let shared = AISerializableValue.object(["value": .string("shared")])
    #expect(isSerializableValue([shared, shared]))
}

@Test func serializableValueRejectsUnsupportedValuesWithoutInvokingCustomCode() {
    final class Reference {
        var next: Reference?
        var invoked = false
        var value: String { invoked = true; return "value" }
    }
    let reference = Reference()
    reference.next = reference
    let callback = { _ = reference.value }
    let invalid: [Any] = [
        callback, reference, NSError(domain: "value", code: 1), ["value": callback],
        [callback], ["key": reference], [ObjectIdentifier(reference): "value"],
        Set([ObjectIdentifier(reference)]), AISerializableValue.bigInt("10.2"),
        AISerializableValue.arrayBufferView(.uint16, Data([1]))
    ]
    for value in invalid { #expect(!isSerializableValue(value)) }
    #expect(!reference.invoked)
    reference.next = nil
}
