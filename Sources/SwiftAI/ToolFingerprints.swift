import CryptoKit
import Foundation
import SwiftAIProvider

public struct AIToolDrift: Equatable, Sendable {
    public let added: [String]
    public let removed: [String]
    public let changed: [String]
}

/// Hashes model-visible tool descriptions, schemas and titles with SHA-256.
public func fingerprintTools(_ tools: [String: AITool]) -> [String: String] {
    tools.mapValues { tool in
        let description: JSONValue = tool.description.map { ["type": "string", "value": .string($0)] } ?? ["type": "none"]
        let schema = canonicalJSON(tool.parameters)
        // Upstream's canonical JS preimage contains "title":undefined when
        // omitted. Retain this marker for cross-platform digest comparison.
        let title = tool.title.map { canonicalJSON(.string($0)) } ?? "undefined"
        let payload = "{\"description\":\(canonicalJSON(description)),\"inputSchema\":\(schema),\"title\":\(title)}"
        return canonicalBase64URL(Data(SHA256.hash(data: Data(payload.utf8))))
    }
}

/// Returns tool names in sorted order for deterministic reporting.
public func detectToolDrift(current: [String: String], baseline: [String: String]) -> AIToolDrift {
    let currentKeys = Set(current.keys)
    let baselineKeys = Set(baseline.keys)
    return AIToolDrift(
        added: currentKeys.subtracting(baselineKeys).sorted(),
        removed: baselineKeys.subtracting(currentKeys).sorted(),
        changed: currentKeys.intersection(baselineKeys).filter { current[$0] != baseline[$0] }.sorted()
    )
}
