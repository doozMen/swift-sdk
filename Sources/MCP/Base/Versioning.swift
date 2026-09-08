/// The Model Context Protocol revision this package speaks.
///
/// Revisions are `YYYY-MM-DD` strings naming the last date backwards-incompatible
/// changes were made. This package is **forward-only**: it speaks exactly one
/// revision and refuses every other one rather than negotiating down. A silent
/// downgrade is the antithesis of forward-only — it turns a clean protocol error
/// into a client that appears to work while receiving a different wire format.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public enum Version {
    /// The single protocol revision this implementation speaks.
    public static let current = "2026-07-28"

    /// All protocol revisions supported by this implementation.
    ///
    /// Deliberately a one-element set: kept as a collection because
    /// `server/discover`'s `supportedVersions` is an array on the wire, and because
    /// the HTTP validators check membership rather than equality.
    public static let supported: Set<String> = [current]

    /// The latest protocol revision supported by this implementation.
    ///
    /// Identical to ``current``; retained because it is the name consumers already
    /// use when stamping a version onto an outgoing request.
    public static let latest = current

    /// Whether this implementation speaks `version`.
    static func supports(_ version: String) -> Bool {
        supported.contains(version)
    }
}
