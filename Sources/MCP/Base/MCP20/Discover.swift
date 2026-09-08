import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// `server/discover` — how a client learns what a server speaks now that there is no
/// handshake.
///
/// The spec: *"Servers **MUST** implement `server/discover`. Clients **MAY** call it
/// but are not required to — version negotiation can also happen inline via
/// per-request `_meta`."* So this is a MUST to implement and never a precondition to
/// enforce: a server that requires it has reinvented `initialize`.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public enum Discover: Method {
    public static let name = "server/discover"

    /// `DiscoverRequest` requires `params` to be present, even though it has no
    /// arguments of its own — `_meta` lives there.
    public struct Parameters: Hashable, Codable, Sendable {
        public init() {}
    }

    public struct Result: Hashable, Codable, Sendable {
        /// Revisions this server speaks. MUST NOT advertise a revision it does not.
        ///
        /// Sorted, because `Set` iteration order varies per process and this is a
        /// CACHEABLE result: an unsorted array would make the same discovery answer
        /// serialise to different bytes on each restart, defeating the client caching
        /// the `ttlMs` invites.
        public let supportedVersions: [String]
        /// What this server offers. MUST agree with the handlers actually registered:
        /// a capability advertised here but not dispatched, or dispatched but not
        /// advertised, is a conformance failure in either direction.
        public let capabilities: Server.Capabilities
        /// Natural-language guidance for a model using this server.
        public let instructions: String?
        /// REQUIRED on every result in this revision.
        public let resultType: ResultType
        /// Caching hint. `DiscoverResult` requires both fields.
        ///
        /// `let`, not `var`: the non-negative clamp lives in ``CacheHint/init``, so a
        /// settable `ttlMs` would let a caller assign a negative TTL after
        /// construction and emit it straight past a guard that looks like it holds.
        public let ttlMs: Int
        public let cacheScope: CacheHint.Scope
        public var _meta: Value?

        public init(
            supportedVersions: [String] = Version.supported.sorted(),
            capabilities: Server.Capabilities,
            instructions: String? = nil,
            resultType: ResultType = .complete,
            cacheHint: CacheHint = .uncacheable,
            _meta: Value? = nil
        ) {
            self.supportedVersions = supportedVersions
            self.capabilities = capabilities
            self.instructions = instructions
            self.resultType = resultType
            self.ttlMs = cacheHint.ttlMs
            self.cacheScope = cacheHint.cacheScope
            self._meta = _meta
        }

        /// Who the server says it is.
        ///
        /// The spec moved this out of the result body and into
        /// `_meta["io.modelcontextprotocol/serverInfo"]`, where it is a SHOULD on
        /// every response rather than a field of discovery specifically. This reads it
        /// back so callers do not each hand-roll the same `_meta` dig — and returns
        /// `nil` honestly when the server chose not to send it.
        ///
        /// It is self-reported and unverified: fine for display, logging and
        /// debugging, never for a security decision.
        public var serverInfo: Server.Info? {
            guard case .object(let meta) = _meta,
                let value = meta[MCP20.MetaKey.serverInfo],
                let data = try? JSONEncoder().encode(value)
            else { return nil }
            return try? JSONDecoder().decode(Server.Info.self, from: data)
        }
    }
}

