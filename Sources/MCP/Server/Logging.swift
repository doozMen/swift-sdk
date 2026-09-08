import Foundation

/// The Model Context Protocol (MCP) provides a standardized way for servers to send
/// structured log messages to clients. Clients can control logging verbosity by setting
/// minimum log levels, with servers sending notifications containing severity levels,
/// optional logger names, and arbitrary JSON-serializable data.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public enum LogLevel: String, Hashable, Codable, Sendable, CaseIterable {
    /// Detailed debugging information
    case debug
    /// General informational messages
    case info
    /// Normal but significant events
    case notice
    /// Warning conditions
    case warning
    /// Error conditions
    case error
    /// Critical conditions
    case critical
    /// Action must be taken immediately
    case alert
    /// System is unusable
    case emergency
}

// MARK: - Log Level Selection
//
// `logging/setLevel` was removed in MCP 2026-07-28. A client now names the level it
// wants per request, in `_meta["io.modelcontextprotocol/logLevel"]`, and its ABSENCE
// means the server MUST NOT send log notifications for that request at all. Read it
// from ``Server/currentHandlerContext``'s ``Server/HandlerContext/requestMeta``.
//
// The `logging` capability itself is deprecated in this revision, with the spec's
// stated replacement being stderr over stdio or OpenTelemetry.

// MARK: - Log Message Notification

/// Servers send log messages using `notifications/message` notifications.
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public struct LogMessageNotification: Notification {
    public static let name = "notifications/message"

    public struct Parameters: Hashable, Codable, Sendable {
        /// The severity level of the log message
        public let level: LogLevel
        /// Optional logger name to identify the source
        public let logger: String?
        /// Arbitrary JSON-serializable data for the log message
        public let data: Value

        public init(
            level: LogLevel,
            logger: String? = nil,
            data: Value
        ) {
            self.level = level
            self.logger = logger
            self.data = data
        }
    }
}
