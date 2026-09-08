/// `subscriptions/listen` — the replacement for the standalone HTTP GET SSE stream and
/// for `resources/subscribe`.
///
/// The point of folding these into one long-lived request is uniformity: *"Replaces the
/// previous HTTP GET endpoint and ensures consistent behavior between HTTP and STDIO."*
/// A stdio server can now stream server-initiated notifications the same way an HTTP
/// one does, because both are just a request that stays open.
///
/// Every notification type is **opt-in**. The server MUST NOT send a type the client
/// did not name in ``Parameters/notifications``, which is a real behavioural
/// obligation, not a filter of convenience.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public enum SubscriptionsListen: Method {
    public static let name = "subscriptions/listen"

    /// The notification types a client opts into on one stream.
    public struct Filter: Hashable, Codable, Sendable {
        public var toolsListChanged: Bool?
        public var promptsListChanged: Bool?
        public var resourcesListChanged: Bool?
        /// Resource URIs to receive `notifications/resources/updated` for. This is
        /// what `resources/subscribe` became.
        public var resourceSubscriptions: [String]?

        public init(
            toolsListChanged: Bool? = nil,
            promptsListChanged: Bool? = nil,
            resourcesListChanged: Bool? = nil,
            resourceSubscriptions: [String]? = nil
        ) {
            self.toolsListChanged = toolsListChanged
            self.promptsListChanged = promptsListChanged
            self.resourcesListChanged = resourcesListChanged
            self.resourceSubscriptions = resourceSubscriptions
        }

        /// Whether this filter admits `method`, for the notification types that are
        /// gated by a boolean rather than by a URI list.
        public func admits(notification method: String) -> Bool {
            switch method {
            case ToolListChangedNotification.name: return toolsListChanged == true
            case PromptListChangedNotification.name: return promptsListChanged == true
            case ResourceListChangedNotification.name: return resourcesListChanged == true
            case ResourceUpdatedNotification.name:
                return !(resourceSubscriptions ?? []).isEmpty
            default:
                // Anything else is not a subscribable type, so it is not carried on a
                // listen stream at all.
                return false
            }
        }

        /// Whether this filter admits an update for `uri`.
        ///
        /// A notification MAY name a sub-resource of what was subscribed to, so a
        /// prefix match is correct here and an equality check would drop valid updates.
        public func admits(resourceURI uri: String) -> Bool {
            (resourceSubscriptions ?? []).contains { uri == $0 || uri.hasPrefix($0) }
        }

        /// The subset of this filter a server can actually honour.
        ///
        /// The acknowledgement must report only types the server supports — asking for
        /// `promptsListChanged` from a server with no prompts is answered by omitting
        /// it, not by an error.
        public func honoured(given capabilities: Server.Capabilities) -> Filter {
            Filter(
                toolsListChanged: (toolsListChanged == true
                    && capabilities.tools?.listChanged == true) ? true : nil,
                promptsListChanged: (promptsListChanged == true
                    && capabilities.prompts?.listChanged == true) ? true : nil,
                resourcesListChanged: (resourcesListChanged == true
                    && capabilities.resources?.listChanged == true) ? true : nil,
                resourceSubscriptions: (capabilities.resources?.subscribe == true)
                    ? resourceSubscriptions : nil
            )
        }
    }

    public struct Parameters: Hashable, Codable, Sendable {
        public var notifications: Filter

        public init(notifications: Filter) {
            self.notifications = notifications
        }
    }

    /// Sent only when the server tears the subscription down gracefully. An abrupt
    /// transport close carries no response at all, which is why a client must treat a
    /// dropped stream and a returned result as different events.
    public struct Result: Hashable, Codable, Sendable {
        public var resultType: ResultType
        public var _meta: Value

        public init(subscriptionID: ID, serverInfo: Server.Info? = nil) {
            self.resultType = .complete
            var meta: [String: Value] = [
                MCP20.MetaKey.subscriptionID: subscriptionID.asValue
            ]
            if let serverInfo, let encoded = try? Value(serverInfo) {
                meta[MCP20.MetaKey.serverInfo] = encoded
            }
            self._meta = .object(meta)
        }
    }
}

/// Acknowledges a `subscriptions/listen` stream and reports what the server agreed to
/// send on it.
///
/// This MUST be the **first** message carrying the subscription's id. A client that
/// receives any other notification for the subscription first has been given a
/// non-conformant stream, so servers must emit this before wiring anything up.
public struct SubscriptionsAcknowledgedNotification: Notification {
    public static let name = "notifications/subscriptions/acknowledged"

    public struct Parameters: Hashable, Codable, Sendable {
        /// The subset of the requested types the server will honour.
        public var notifications: SubscriptionsListen.Filter
        public var _meta: Value?

        public init(notifications: SubscriptionsListen.Filter, subscriptionID: ID) {
            self.notifications = notifications
            self._meta = .object([MCP20.MetaKey.subscriptionID: subscriptionID.asValue])
        }
    }
}

extension ID {
    /// This id as a JSON value, preserving whether it was a string or a number —
    /// `RequestId` is `string | integer` on the wire and a client correlating on it
    /// will not match `"7"` against `7`.
    var asValue: Value {
        switch self {
        case .string(let s): return .string(s)
        case .number(let n): return .int(n)
        }
    }
}
