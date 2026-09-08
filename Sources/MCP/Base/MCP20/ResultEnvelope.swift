import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import class Foundation.NSLock

/// What kind of result a response carries.
///
/// MCP 2026-07-28 makes this field REQUIRED on **every** result — not only on the
/// cacheable ones — because a result is no longer self-describing: the same method
/// may answer with its final payload or with a request for more input.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public enum ResultType: String, Hashable, Codable, Sendable {
    /// The request completed and the result holds the final content.
    case complete
    /// The request needs more input; the result holds an ``InputRequiredResult``.
    case inputRequired = "input_required"
}

/// How long, and to whom, a result may be cached (SEP-2549).
///
/// This revision makes `ttlMs` and `cacheScope` REQUIRED on the list/read results,
/// alongside `resultType`. A server that has nothing useful to say still has to say
/// something, so ``CacheHint/uncacheable`` is the honest default: stale immediately,
/// never shared across authorization contexts.
public struct CacheHint: Hashable, Codable, Sendable {
    /// Whether the payload may be shared across authorization contexts.
    public enum Scope: String, Hashable, Codable, Sendable {
        /// Contains no user-specific data; any intermediary may cache and share it.
        case `public`
        /// May be reused only within the same authorization context.
        case `private`
    }

    /// How long the client may treat the result as fresh. `0` means immediately stale.
    public var ttlMs: Int
    /// Whether the result may cross authorization contexts.
    public var cacheScope: Scope

    public init(ttlMs: Int = 0, cacheScope: Scope = .private) {
        // The schema constrains ttlMs to a non-negative integer; clamp rather than
        // trap, since a negative TTL from a caller means "don't cache" not "crash".
        self.ttlMs = max(0, ttlMs)
        self.cacheScope = cacheScope
    }

    /// Stale immediately, never shared. The default for anything not explicitly
    /// marked cacheable by a handler.
    public static let uncacheable = CacheHint(ttlMs: 0, cacheScope: .private)

    /// Fresh for `ttlMs`, safe to share across authorization contexts. Only correct
    /// for payloads that genuinely contain no per-caller data.
    public static func shared(ttlMs: Int) -> CacheHint {
        CacheHint(ttlMs: ttlMs, cacheScope: .public)
    }

    /// Fresh for `ttlMs`, but only within one authorization context.
    public static func perCaller(ttlMs: Int) -> CacheHint {
        CacheHint(ttlMs: ttlMs, cacheScope: .private)
    }
}

/// The methods whose results carry ``CacheHint`` fields under SEP-2549.
///
/// `server/discover` is included: its `DiscoverResult` requires `ttlMs` and
/// `cacheScope` just like the list results do.
enum CacheableMethods {
    static let all: Set<String> = [
        Discover.name,
        ListTools.name,
        ListPrompts.name,
        ListResources.name,
        ListResourceTemplates.name,
        ReadResource.name,
    ]
}

/// A mutable slot a method handler can write a ``CacheHint`` into.
///
/// A handler returns a typed `Result` that has no room for transport concerns, so the
/// hint travels beside it. Reference semantics are the point: the dispatcher reads the
/// box *after* the handler returns.
public final class CacheHintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _hint: CacheHint?

    init() {}

    /// The hint a handler set, if any.
    public var hint: CacheHint? {
        lock.lock()
        defer { lock.unlock() }
        return _hint
    }

    /// Declare how the in-flight result may be cached.
    public func set(_ hint: CacheHint) {
        lock.lock()
        defer { lock.unlock() }
        _hint = hint
    }
}

/// Stamps the fields this revision requires onto an already-encoded result value.
///
/// The alternative — a required `resultType` initializer parameter on every `Result`
/// struct — would break the source of every consumer that constructs one, for a field
/// no consumer should ever have to think about. So the value is stamped at the single
/// point where the server hands a result to a transport, where it is already a
/// ``Value`` and still fully typed.
enum ResultEnvelope {
    /// Add `resultType`, and the cache fields when `method` is cacheable.
    ///
    /// A `resultType` already present is never overwritten: a handler that returned
    /// `input_required` means it.
    static func stamp(
        _ result: Value,
        method: String,
        cacheHint: CacheHint?,
        serverInfo: Server.Info?
    ) -> Value {
        guard case .object(var fields) = result else {
            // A non-object result cannot carry the required field. This revision has
            // no such result — every `Result` in the schema is an object — so rather
            // than silently dropping a MUST, wrap it where a client can still find it.
            return .object([
                "resultType": .string(ResultType.complete.rawValue),
                "value": result,
            ])
        }

        if fields["resultType"] == nil {
            fields["resultType"] = .string(ResultType.complete.rawValue)
        }

        if CacheableMethods.all.contains(method) {
            let hint = cacheHint ?? .uncacheable
            if fields["ttlMs"] == nil { fields["ttlMs"] = .int(hint.ttlMs) }
            if fields["cacheScope"] == nil {
                fields["cacheScope"] = .string(hint.cacheScope.rawValue)
            }
        }

        // "Servers SHOULD include this field on every response unless specifically
        // configured not to do so."
        if let serverInfo {
            var meta: [String: Value]
            if case .object(let existing) = fields["_meta"] { meta = existing } else { meta = [:] }
            if meta[MCP20.MetaKey.serverInfo] == nil,
                let encoded = try? Value(serverInfo)
            {
                meta[MCP20.MetaKey.serverInfo] = encoded
            }
            if !meta.isEmpty { fields["_meta"] = .object(meta) }
        }

        return .object(fields)
    }
}
