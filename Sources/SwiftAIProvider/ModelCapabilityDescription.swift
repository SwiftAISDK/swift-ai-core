import Foundation

/// Read-only catalog metadata for a named provider model.
/// A description is independent of credentials, network access and request defaults.
public struct AIModelCapabilityDescription: Sendable, Equatable, Codable {
    public struct Availability: Sendable, Equatable, Codable {
        public let status: String
        public let reason: String

        public init(status: String, reason: String) {
            self.status = status
            self.reason = reason
        }
    }

    public struct Endpoint: Sendable, Equatable, Codable {
        public struct Option: Sendable, Equatable, Codable {
            public let description: String
            public let support: AIModelFeatureSupport

            public init(description: String, support: AIModelFeatureSupport) {
                self.description = description
                self.support = support
            }
        }

        public let operation: String
        /// Capabilities vary by endpoint and can include provider-specific limits.
        public let capabilities: JSONValue
        public let providerOptions: [String: Option]?

        public init(operation: String, capabilities: JSONValue, providerOptions: [String: Option]? = nil) {
            self.operation = operation
            self.capabilities = capabilities
            self.providerOptions = providerOptions
        }
    }

    public let provider: String
    public let modelID: String
    public let endpoints: [String: Endpoint]
    public let availability: Availability?

    public init(provider: String, modelID: String, endpoints: [String: Endpoint], availability: Availability? = nil) {
        self.provider = provider
        self.modelID = modelID
        self.endpoints = endpoints
        self.availability = availability
    }
}

/// A provider's published endpoint descriptions, grouped by models with identical metadata.
public struct AIModelCapabilityCatalog: Sendable {
    private struct Group: Decodable {
        let modelIDs: [String]
        let endpoints: [String: AIModelCapabilityDescription.Endpoint]
        let availability: AIModelCapabilityDescription.Availability?
    }

    private let provider: String
    private let entries: [String: Group]

    public init(provider: String, groupsJSON: String) throws {
        self.provider = provider
        let groups = try JSONDecoder().decode([Group].self, from: Data(groupsJSON.utf8))
        var entries: [String: Group] = [:]
        for group in groups {
            for modelID in group.modelIDs {
                guard entries.updateValue(group, forKey: modelID) == nil else {
                    throw AIError.invalidArgument(argument: "modelID", message: "Duplicate \(provider) catalog entry '\(modelID)'.")
                }
            }
        }
        self.entries = entries
    }

    public func description(for modelID: String) -> AIModelCapabilityDescription? {
        guard let group = entries[modelID] ?? entries["*"] else { return nil }
        return AIModelCapabilityDescription(provider: provider, modelID: modelID, endpoints: group.endpoints, availability: group.availability)
    }
}
