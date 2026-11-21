import Foundation

/// Schema of `Support/ModelManifest.json`, embedded in the signed app. Verification lives in
/// `LVModelAssets`; adapters only ever receive a `VerifiedComponent`.
public struct ModelManifest: Sendable, Codable, Equatable {
    public struct Source: Sendable, Codable, Equatable {
        public let repo: String
        public let revision: String
        public let upstream: String?
    }

    public struct FileEntry: Sendable, Codable, Equatable {
        public let path: String
        public let bytes: Int64
        public let sha256: String
    }

    public struct Component: Sendable, Codable, Equatable {
        public let id: String
        public let kind: ModelKind
        public let directory: String
        public let source: Source
        public let license: String
        public let contract: [String: JSONValue]
        public let computeUnits: [String: String]
        public let files: [FileEntry]
    }

    public struct Platform: Sendable, Codable, Equatable {
        public let architecture: String
        public let minimumMacOS: String
    }

    public let schemaVersion: Int
    public let assetSetId: String
    public let approvalStatus: String
    public let platform: Platform
    public let adapterContract: String
    public let notes: String?
    public let components: [Component]

    public static let supportedSchemaVersion = 1

    public func component(_ kind: ModelKind) -> Component? {
        components.first { $0.kind == kind }
    }
}

/// Minimal JSON value for contract dictionaries.
public enum JSONValue: Sendable, Codable, Equatable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    public var intValue: Int? { if case .number(let d) = self { return Int(exactly: d) } else { return nil } }
    public var doubleValue: Double? { if case .number(let d) = self { return d } else { return nil } }
    public var intArray: [Int]? {
        if case .array(let a) = self { let v = a.compactMap(\.intValue); return v.count == a.count ? v : nil }
        return nil
    }
}

/// A manifest component whose every file has been size- and SHA-256-verified in `directory`.
/// Only `LVModelAssets` constructs these in production; tests may construct them directly.
public struct VerifiedComponent: Sendable, Equatable {
    public let assetSetId: String
    public let component: ModelManifest.Component
    public let directory: URL

    public init(assetSetId: String, component: ModelManifest.Component, directory: URL) {
        self.assetSetId = assetSetId
        self.component = component
        self.directory = directory
    }

    public var descriptor: ModelDescriptor {
        ModelDescriptor(kind: component.kind, assetSetId: assetSetId, componentId: component.id, revision: component.source.revision)
    }

    public func contractInt(_ key: String) throws -> Int {
        guard let v = component.contract[key]?.intValue else {
            throw ModelError.contractViolation(component: component.id, reason: "missing integer contract key \(key)")
        }
        return v
    }
}

/// Locates and verifies provisioned model components. Implemented by `LVModelAssets`.
public protocol ModelAssetProviding: Sendable {
    var manifest: ModelManifest { get }
    /// Verifies size + SHA-256 of every listed file and rejects unlisted files. Expensive: hashes ~700 MB.
    func verify(_ kind: ModelKind) throws -> VerifiedComponent
    /// Cheap check (existence + sizes) for UI status. Never a substitute for `verify` before load.
    func quickStatus(_ kind: ModelKind) -> ModelAssetStatus
}

public enum ModelAssetStatus: Sendable, Equatable {
    case ready
    case notProvisioned
    case invalid(ModelError)
}
