import struct Foundation.Data

/// Names and constants the MCP 2026-07-28 wire fixes.
///
/// This revision moves routing and identity out of a stateful handshake and into
/// per-request headers and `_meta`. Collecting the exact strings here keeps the
/// transport, the validators and the conformance server from drifting apart — a
/// mistyped key is a silent conformance failure, not a compile error.
public enum MCP20 {
    /// Protocol-significant HTTP headers.
    public enum Header {
        /// The revision the request is written in. REQUIRED on every request, and it
        /// MUST equal `_meta["io.modelcontextprotocol/protocolVersion"]`.
        public static let protocolVersion = "MCP-Protocol-Version"
        /// Mirrors the body's `method`. REQUIRED on requests.
        public static let method = "Mcp-Method"
        /// Mirrors the body's subject — `params.name` for tools and prompts,
        /// `params.uri` for resources.
        public static let name = "Mcp-Name"
    }

    /// Reserved `_meta` keys. The `io.modelcontextprotocol/` prefix is reserved by
    /// the spec for protocol-level metadata.
    public enum MetaKey {
        /// The revision this request is written in. REQUIRED.
        public static let protocolVersion = "io.modelcontextprotocol/protocolVersion"
        /// What the client can do, declared per-request. REQUIRED — servers MUST NOT
        /// infer capabilities from an earlier request.
        public static let clientCapabilities = "io.modelcontextprotocol/clientCapabilities"
        /// Who the client is. Optional, display/logging only.
        public static let clientInfo = "io.modelcontextprotocol/clientInfo"
        /// The log level the client opts into for this request. Absent means the
        /// server MUST NOT send log notifications — this replaces `logging/setLevel`.
        public static let logLevel = "io.modelcontextprotocol/logLevel"
        /// Who the server is. SHOULD be present on every response.
        public static let serverInfo = "io.modelcontextprotocol/serverInfo"
        /// Correlates a notification with the `subscriptions/listen` stream that asked
        /// for it.
        public static let subscriptionID = "io.modelcontextprotocol/subscriptionId"
    }

    /// Methods this revision removed. They are answered `404` + `-32601` rather than
    /// served, because answering them at all is the backward compatibility this
    /// revision exists to end.
    ///
    /// `initialize` and `notifications/initialized` are gone with the handshake;
    /// `ping` is gone outright; `logging/setLevel` is replaced by the per-request
    /// ``MetaKey/logLevel``; resource subscribe/unsubscribe are replaced by
    /// ``SubscriptionsListen``.
    public static let removedMethods: Set<String> = [
        "initialize",
        "notifications/initialized",
        "ping",
        "logging/setLevel",
        "resources/subscribe",
        "resources/unsubscribe",
        "tasks/create",
        "tasks/get",
        "tasks/list",
        "tasks/cancel",
        "tasks/result",
    ]

    /// Methods that MUST mirror their subject in ``Header/name``.
    static let nameMirroredMethods: Set<String> = [
        CallTool.name,
        ReadResource.name,
        GetPrompt.name,
    ]

    /// A header value that is not ASCII-safe travels as `=?base64?<b64>?=` and MUST be
    /// decoded before it is compared with the body (SEP-2243).
    ///
    /// Tool and resource names may legitimately contain non-ASCII characters, which
    /// cannot be put in an HTTP header field value directly.
    public static func decodeHeaderValue(_ value: String) -> String {
        let prefix = "=?base64?"
        let suffix = "?="
        guard value.hasPrefix(prefix), value.hasSuffix(suffix), value.count > prefix.count + suffix.count
        else { return value }
        let start = value.index(value.startIndex, offsetBy: prefix.count)
        let end = value.index(value.endIndex, offsetBy: -suffix.count)
        guard let data = Data(base64Encoded: String(value[start..<end])),
            let decoded = String(data: data, encoding: .utf8)
        else {
            // An undecodable sentinel is compared verbatim, so it fails the mirror
            // check and produces -32020 rather than being quietly accepted.
            return value
        }
        return decoded
    }

    /// Encode `value` as a header field value, using the base64 sentinel when it is
    /// not safe to send literally.
    public static func encodeHeaderValue(_ value: String) -> String {
        let safe = value.unicodeScalars.allSatisfy { scalar in
            // Printable ASCII excluding DEL. Anything else — including a bare newline,
            // which would split the header — has to be wrapped.
            scalar.value >= 0x20 && scalar.value < 0x7F
        }
        if safe { return value }
        return "=?base64?" + Data(value.utf8).base64EncodedString() + "?="
    }
}
