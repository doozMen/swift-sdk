import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// The per-request metadata MCP 2026-07-28 requires in place of a handshake.
///
/// With `initialize` gone, every request carries its own protocol version and its own
/// capability declaration. The spec is explicit that this is not an optimisation:
/// *"Servers MUST NOT infer capabilities from prior requests."* Two requests from the
/// same client may legitimately declare different capabilities.
public struct RequestMeta: Hashable, Codable, Sendable {
    /// The revision this request is written in. REQUIRED.
    public var protocolVersion: String
    /// What the client can do, for this request only. REQUIRED; an empty object means
    /// "no optional capabilities".
    public var clientCapabilities: Client.Capabilities
    /// Who the client is. Optional, and for display only — never a security input.
    public var clientInfo: Client.Info?
    /// The level of log notification the client opts into for this request. Absent
    /// means the server MUST NOT send any.
    public var logLevel: LogLevel?
    /// An opaque token the client attached to receive progress notifications.
    public var progressToken: Value?

    public init(
        protocolVersion: String = Version.current,
        clientCapabilities: Client.Capabilities = .init(),
        clientInfo: Client.Info? = nil,
        logLevel: LogLevel? = nil,
        progressToken: Value? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.clientCapabilities = clientCapabilities
        self.clientInfo = clientInfo
        self.logLevel = logLevel
        self.progressToken = progressToken
    }

    /// Why a `_meta` object was rejected.
    ///
    /// Each case is a distinct spec violation with its own error code, so the caller
    /// can be told which rule it broke rather than just "bad request".
    public enum Invalid: Swift.Error, Hashable, Sendable {
        /// No `_meta` at all, or a required key missing from it. `-32602`.
        case missing(key: String)
        /// `_meta` protocol version is not one this implementation speaks. `-32022`.
        case unsupportedVersion(requested: String)
        /// The `_meta` version and the `MCP-Protocol-Version` header disagree. The
        /// spec: *"this value MUST match the `MCP-Protocol-Version` header;
        /// otherwise the server MUST return a `400 Bad Request`"*. `-32020`.
        case versionHeaderMismatch(meta: String, header: String)

        /// The error to answer this violation with.
        public var error: MCPError {
            switch self {
            case .missing(let key):
                return .invalidParams("_meta.\(key) is required in MCP \(Version.current)")
            case .unsupportedVersion(let requested):
                return .unsupportedProtocolVersion(
                    requested: requested, supported: Array(Version.supported))
            case .versionHeaderMismatch(let meta, let header):
                return .headerMismatch(
                    "_meta.\(MCP20.MetaKey.protocolVersion) (\(meta)) does not match the "
                        + "\(MCP20.Header.protocolVersion) header (\(header))")
            }
        }
    }

    /// Read and validate the `_meta` object of a request's `params`.
    ///
    /// - Parameters:
    ///   - params: the request's `params` value, or `nil` when absent.
    ///   - headerVersion: the `MCP-Protocol-Version` header value, when the transport
    ///     is HTTP. `nil` for stdio and in-memory, where there are no headers to agree
    ///     with and the `_meta` value stands alone.
    public static func validating(
        params: Value?,
        headerVersion: String?
    ) -> Swift.Result<RequestMeta, Invalid> {
        guard case .object(let fields) = params,
            case .object(let meta) = fields["_meta"]
        else {
            return .failure(.missing(key: ""))
        }

        guard case .string(let version) = meta[MCP20.MetaKey.protocolVersion] else {
            return .failure(.missing(key: MCP20.MetaKey.protocolVersion))
        }
        guard case .object = meta[MCP20.MetaKey.clientCapabilities] else {
            return .failure(.missing(key: MCP20.MetaKey.clientCapabilities))
        }
        // Order matters, and this order is the one the conformance suite enforces: the
        // header/`_meta` disagreement is reported FIRST, even when the version is also
        // unsupported. A caller told "-32022 unsupported version" would retry with a
        // different version and never learn that its header and body disagreed; told
        // "-32020 header mismatch" it fixes the actual defect.
        if let headerVersion, headerVersion != version {
            return .failure(.versionHeaderMismatch(meta: version, header: headerVersion))
        }
        guard Version.supports(version) else {
            return .failure(.unsupportedVersion(requested: version))
        }

        var parsed = RequestMeta(protocolVersion: version)
        parsed.clientCapabilities = decode(meta[MCP20.MetaKey.clientCapabilities]) ?? .init()
        parsed.clientInfo = decode(meta[MCP20.MetaKey.clientInfo])
        if case .string(let level) = meta[MCP20.MetaKey.logLevel] {
            parsed.logLevel = LogLevel(rawValue: level)
        }
        parsed.progressToken = meta["progressToken"]
        return .success(parsed)
    }

    private static func decode<T: Decodable>(_ value: Value?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Render this metadata as the `_meta` object of an outgoing request.
    public var asMetaObject: Value {
        var meta: [String: Value] = [
            MCP20.MetaKey.protocolVersion: .string(protocolVersion),
            MCP20.MetaKey.clientCapabilities:
                (try? Value(clientCapabilities)) ?? .object([:]),
        ]
        if let clientInfo, let encoded = try? Value(clientInfo) {
            meta[MCP20.MetaKey.clientInfo] = encoded
        }
        if let logLevel { meta[MCP20.MetaKey.logLevel] = .string(logLevel.rawValue) }
        if let progressToken { meta["progressToken"] = progressToken }
        return .object(meta)
    }
}
