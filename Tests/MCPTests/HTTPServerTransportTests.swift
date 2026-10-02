import Foundation
import Testing

@testable import MCP

/// The MCP 2026-07-28 HTTP server wire.
///
/// This file replaces a 1,329-line suite whose 44 tests were largely about
/// `StatefulHTTPServerTransport`, `Mcp-Session-Id`, the standalone GET stream and
/// `Last-Event-ID` replay — none of which exist in this revision. Those tests are
/// DELETED rather than adapted: a session test kept alive by renaming its assertions
/// would report green for a guarantee that is gone.
///
/// What is here instead is the set of behaviours this revision actually requires, and
/// one that no revision requires but the colony fork exists for: refusing a colliding
/// in-flight request id.

// MARK: - Helpers

/// A well-formed 2.0 request body: `_meta` carries the protocol version and the
/// client's capabilities, both REQUIRED now that there is no handshake to declare them.
private func body(
    id: Any? = 1,
    method: String = "tools/list",
    params extra: [String: Any] = [:],
    protocolVersion: String = Version.current,
    capabilities: [String: Any]? = [:]
) -> Data {
    var meta: [String: Any] = ["io.modelcontextprotocol/protocolVersion": protocolVersion]
    if let capabilities {
        meta["io.modelcontextprotocol/clientCapabilities"] = capabilities
    }
    // MERGE a caller's `_meta` rather than overwrite it. Claude sends `progressToken` in
    // the same envelope as the protocol version, and a helper that dropped it could
    // never exercise the progress path the way a real client does.
    if let callerMeta = extra["_meta"] as? [String: Any] {
        meta.merge(callerMeta) { _, caller in caller }
    }
    var params: [String: Any] = extra
    params["_meta"] = meta
    var json: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
    if let id { json["id"] = id }
    return try! JSONSerialization.data(withJSONObject: json)
}

private func post(
    _ data: Data,
    method: String? = "tools/list",
    name: String? = nil,
    protocolVersion: String? = Version.current,
    origin: String? = nil,
    extra: [String: String] = [:]
) -> HTTPRequest {
    var headers: [String: String] = [
        "Content-Type": "application/json",
        "Accept": "application/json",
    ]
    if let protocolVersion { headers[HTTPHeaderName.protocolVersion] = protocolVersion }
    if let method { headers[HTTPHeaderName.method] = method }
    if let name { headers[HTTPHeaderName.name] = name }
    if let origin { headers[HTTPHeaderName.origin] = origin }
    headers.merge(extra) { _, new in new }
    return HTTPRequest(method: "POST", headers: headers, body: data)
}

/// A transport with a live `Server` behind it.
///
/// Needed by any test whose request is EXPECTED TO PASS validation. `handleRequest`
/// parks on a continuation only `Server.send` can resume, so a transport with no
/// server attached never answers an accepted request — it hangs. Refusals return
/// synchronously, which is why a suite full of rejection tests can look healthy while
/// the one "this is allowed through" test blocks forever.
private func servedTransport() async throws -> (StatelessHTTPServerTransport, Server) {
    let transport = StatelessHTTPServerTransport()
    let server = Server(
        name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: false)))
    try await server.start(transport: transport)
    await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }
    return (transport, server)
}

/// The JSON-RPC error object of a response, if it carries one.
private func errorObject(_ response: HTTPResponse) -> [String: Any]? {
    guard let data = response.bodyData,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return json["error"] as? [String: Any]
}

private func responseID(_ response: HTTPResponse) -> Any? {
    guard let data = response.bodyData,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return json["id"]
}

// MARK: - Method surface

@Suite("MCP 2026-07-28 HTTP transport: method surface")
struct HTTPTransportMethodSurfaceTests {
    @Test("GET and DELETE are 405 — the GET stream and session teardown are gone")
    func testNonPostIs405() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        for verb in ["GET", "DELETE", "PUT", "PATCH"] {
            let response = await transport.handleRequest(HTTPRequest(method: verb, headers: [:]))
            #expect(response.statusCode == 405, "\(verb) must be 405")
            #expect(response.headers[HTTPHeaderName.allow] == "POST")
        }
        await transport.disconnect()
    }

    @Test("A notification is 202 Accepted with no body")
    func testNotificationIsAccepted() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            post(
                body(id: nil, method: "notifications/cancelled"),
                method: "notifications/cancelled"))
        #expect(response.statusCode == 202)
        #expect(response.bodyData == nil)
        await transport.disconnect()
    }

    @Test("A removed method is 404 + -32601, never served")
    func testRemovedMethodsAre404() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // `initialize` is the one that matters most: before this revision it returned
        // 200 and negotiated a version, which is exactly the backward compatibility a
        // forward-only server must stop offering.
        for removed in [
            "initialize", "ping", "logging/setLevel", "resources/subscribe",
            "resources/unsubscribe",
        ] {
            let response = await transport.handleRequest(
                post(body(method: removed), method: removed))
            #expect(response.statusCode == 404, "\(removed) must be 404")
            #expect(errorObject(response)?["code"] as? Int == -32601)
        }
        await transport.disconnect()
    }

    @Test("An empty or unparseable body is a parse error, not a crash")
    func testMalformedBodies() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let empty = await transport.handleRequest(
            HTTPRequest(method: "POST", headers: ["Content-Type": "application/json"], body: Data()))
        #expect(empty.statusCode == 400)

        let garbage = await transport.handleRequest(
            HTTPRequest(
                method: "POST", headers: ["Content-Type": "application/json"],
                body: Data("not json".utf8)))
        #expect(garbage.statusCode == 400)
        await transport.disconnect()
    }
}

// MARK: - Request validation

@Suite("MCP 2026-07-28 HTTP transport: request validation")
struct HTTPTransportValidationTests {
    @Test("The protocol version header is required")
    func testVersionHeaderRequired() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let response = await transport.handleRequest(post(body(), protocolVersion: nil))
        #expect(response.statusCode == 400)
        #expect(errorObject(response)?["code"] as? Int == -32020)
        await transport.disconnect()
    }

    @Test("An unsupported version is -32022 and names what IS supported")
    func testUnsupportedVersion() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let response = await transport.handleRequest(
            post(body(protocolVersion: "2025-11-25"), protocolVersion: "2025-11-25"))
        #expect(response.statusCode == 400)
        let error = errorObject(response)
        #expect(error?["code"] as? Int == -32022)
        // `data.supported` is REQUIRED for this code: without it a client is told to
        // retry but not what to retry with.
        let data = error?["data"] as? [String: Any]
        #expect(data?["supported"] as? [String] == ["2026-07-28"])
        #expect(data?["requested"] as? String == "2025-11-25")
        await transport.disconnect()
    }

    @Test("Header and _meta disagreeing on the version is -32020, NOT -32022")
    func testVersionMismatchBeatsUnsupported() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // Both values are individually plausible; the defect is that they differ. A
        // caller told "-32022 unsupported" would retry with another version and never
        // learn its header and body disagreed.
        let response = await transport.handleRequest(
            post(body(protocolVersion: Version.current), protocolVersion: "2025-11-25"))
        #expect(response.statusCode == 400)
        #expect(errorObject(response)?["code"] as? Int == -32020)
        await transport.disconnect()
    }

    @Test("A missing _meta envelope is -32602, per key")
    func testMetaEnvelopeRequired() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // No `_meta` at all.
        let bare = try! JSONSerialization.data(
            withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:] as [String: Any],
            ] as [String: Any])
        let noMeta = await transport.handleRequest(post(bare))
        #expect(noMeta.statusCode == 400)
        #expect(errorObject(noMeta)?["code"] as? Int == -32602)

        // Present, but missing the required capabilities declaration.
        let noCaps = await transport.handleRequest(post(body(capabilities: nil)))
        #expect(noCaps.statusCode == 400)
        #expect(errorObject(noCaps)?["code"] as? Int == -32602)
        await transport.disconnect()
    }

    @Test("Mcp-Method must be present and must mirror the body")
    func testMethodMirror() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let missing = await transport.handleRequest(post(body(), method: nil))
        #expect(missing.statusCode == 400)
        #expect(errorObject(missing)?["code"] as? Int == -32020)

        let wrong = await transport.handleRequest(post(body(), method: "prompts/list"))
        #expect(wrong.statusCode == 400)
        #expect(errorObject(wrong)?["code"] as? Int == -32020)
        await transport.disconnect()
    }

    @Test("Mcp-Name must mirror the subject, and is required where the method has one")
    func testNameMirror() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let call = body(method: "tools/call", params: ["name": "add"])

        let missing = await transport.handleRequest(post(call, method: "tools/call"))
        #expect(missing.statusCode == 400)
        #expect(errorObject(missing)?["code"] as? Int == -32020)

        let wrong = await transport.handleRequest(
            post(call, method: "tools/call", name: "subtract"))
        #expect(wrong.statusCode == 400)
        #expect(errorObject(wrong)?["code"] as? Int == -32020)
        await transport.disconnect()
    }

    @Test("A non-ASCII subject travels base64-encoded and compares equal once decoded")
    func testNameSentinelDecoding() async throws {
        // A tool name may legitimately contain characters that cannot go in an HTTP
        // header value at all, which is what the sentinel exists for. Without decoding
        // before comparison, every such tool would be unreachable.
        let toolName = "café_lookup"
        let encoded = MCP20.encodeHeaderValue(toolName)
        #expect(encoded.hasPrefix("=?base64?"))
        #expect(MCP20.decodeHeaderValue(encoded) == toolName)

        // An ASCII-safe name is sent literally rather than needlessly wrapped.
        #expect(MCP20.encodeHeaderValue("add") == "add")
        // An undecodable sentinel is returned verbatim, so it FAILS the mirror check
        // rather than being quietly accepted.
        #expect(MCP20.decodeHeaderValue("=?base64?!!!not-base64!!!?=") == "=?base64?!!!not-base64!!!?=")
    }

    @Test("An invalid Origin is 403; an ABSENT Origin is allowed")
    func testOriginValidation() async throws {
        // A live server, because the second half of this test asserts a request is
        // SERVED rather than refused, and only a server can answer one.
        let (transport, server) = try await servedTransport()

        let evil = await transport.handleRequest(post(body(), origin: "http://evil.example"))
        #expect(evil.statusCode == 403)

        // The spec conditions the rejection on "present and invalid". Rejecting an
        // ABSENT Origin would break every non-browser client, which never sends one —
        // so this must be a 200, not merely "not a 403".
        let absent = await transport.handleRequest(post(body(), origin: nil))
        #expect(absent.statusCode == 200)

        // Loopback is explicitly allowed so a local connector never breaks.
        let local = await transport.handleRequest(post(body(), origin: "http://localhost:3000"))
        #expect(local.statusCode == 200)

        await server.stop()
    }

    @Test("Every refusal echoes the request id — `null` is not correlatable")
    func testErrorsEchoRequestID() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // A numeric id must come back as a number, and a string id as a string:
        // `RequestId` is `string | integer` on the wire, and a client matching on it
        // will not match "7" against 7.
        let numeric = await transport.handleRequest(post(body(id: 7), method: nil))
        #expect(responseID(numeric) as? Int == 7)

        let string = await transport.handleRequest(post(body(id: "abc"), method: nil))
        #expect(responseID(string) as? String == "abc")
        await transport.disconnect()
    }
}

// MARK: - The guard this fork exists for

@Suite("MCP 2026-07-28 HTTP transport: in-flight requests sharing an id")
struct HTTPTransportCollisionTests {
    /// Fix B retired the guard this suite was named for. Fork `.1` refused the second
    /// of two in-flight requests with one id (409), because all its state was keyed on
    /// the client's id. Two such requests are ordinary — every Claude Code session counts
    /// from 0 — so the transport now mints its own id for each: neither is refused, and
    /// neither can displace the other.
    @Test("Two requests in flight with the same id are both answered, each with its own result", .timeLimit(.minutes(1)))
    func testDuplicateInFlightIDsBothServed() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(300))

        async let first = transport.handleRequest(call("slow", id: 7))
        try await Task.sleep(for: .milliseconds(50))
        async let second = transport.handleRequest(call("quick", id: 7))
        let (a, b) = await (first, second)

        #expect(a.statusCode == 200)
        #expect(b.statusCode == 200)
        #expect(responseID(a) as? Int == 7)
        #expect(responseID(b) as? Int == 7)
        #expect(resultText(a) == "slow")
        #expect(resultText(b) == "quick")

        await server.stop()
    }

    /// Why the old guard was not merely tidiness, and why minting keeps its promise.
    ///
    /// A handler reads its caller's HTTP request through `Server.currentHandlerContext`.
    /// Keyed on the client's id, a second request with that id would have overwritten
    /// the first one's entry, and the first caller's handler would have read ANOTHER
    /// caller's `Authorization` header (upstream #267).
    @Test("Each in-flight request's handler reads its own caller's HTTP request", .timeLimit(.minutes(1)))
    func testHTTPContextNeverCrosses() async throws {
        let (transport, server) = try await lifecycleTransport()

        async let alice = transport.handleRequest(
            call("whoami", id: 7, extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        async let bob = transport.handleRequest(
            call("whoami", id: 7, extra: [HTTPHeaderName.authorization: "Bearer bob-token"]))
        let (a, b) = await (alice, bob)

        #expect(resultText(a) == "Bearer alice-token")
        #expect(resultText(b) == "Bearer bob-token")

        await server.stop()
    }

    @Test("An id is reusable once its exchange has completed")
    func testIDReusableAfterCompletion() async throws {
        // Sequential reuse is ordinary — most clients start their id sequence at 1 on
        // every connection — and refusing it would break them.
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: transport)
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }

        let first = await transport.handleRequest(post(body(id: 1)))
        #expect(first.statusCode == 200)
        let second = await transport.handleRequest(post(body(id: 1)))
        #expect(second.statusCode == 200)

        await server.stop()
    }
}

// MARK: - Every exit frees the id

/// Resumes a continuation exactly once, whichever racer gets there first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// `body()`'s result within `limit`, or `nil` if it was still running.
///
/// Not a task group: a group waits for every child, and the thing under test here is
/// precisely an exchange parked on a continuation that ignores cancellation. Racing
/// two unstructured tasks lets the test go red in seconds instead of hanging the run;
/// the orphan is released when the test stops its server.
private func within<T: Sendable>(
    _ limit: Duration, _ body: @escaping @Sendable () async -> T
) async -> T? {
    await withCheckedContinuation { continuation in
        let gate = ResumeOnce<T?>(continuation)
        Task { gate.resume(await body()) }
        Task {
            try? await Task.sleep(for: limit)
            gate.resume(nil)
        }
    }
}

/// The JSON-RPC messages an SSE response carried, or `nil` if the transport never
/// finished the stream within `limit`.
private func drain(_ response: HTTPResponse, within limit: Duration = .seconds(5)) async
    -> [[String: Any]]?
{
    guard case .stream(let stream, _) = response else { return [] }
    let frames: [Data]? = await within(limit) {
        var collected: [Data] = []
        do {
            for try await frame in stream { collected.append(frame) }
        } catch {}
        return collected
    }
    return frames?.compactMap { frame in
        guard let text = String(data: frame, encoding: .utf8),
            let line = text.split(separator: "\n").first(where: { $0.hasPrefix("data: ") }),
            let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))
        else { return nil }
        return json as? [String: Any]
    }
}

/// A `tools/call` request the way Claude Code sends one: `progressToken` in `_meta`.
private func call(
    _ tool: String, id: Any, progressToken: Any? = nil,
    extra: [String: String] = [:]
) -> HTTPRequest {
    var params: [String: Any] = ["name": tool, "arguments": [:] as [String: Any]]
    if let progressToken { params["_meta"] = ["progressToken": progressToken] }
    return post(
        body(id: id, method: "tools/call", params: params),
        method: "tools/call", name: tool, extra: extra)
}

private func cancel(_ requestID: Any) -> HTTPRequest {
    post(
        body(
            id: nil, method: "notifications/cancelled",
            params: ["requestId": requestID, "reason": "user pressed Esc"]),
        method: "notifications/cancelled")
}

private func listen(id: Any) -> HTTPRequest {
    post(
        body(
            id: id, method: "subscriptions/listen",
            params: ["notifications": ["toolsListChanged": true]]),
        method: "subscriptions/listen")
}

/// A live server with the three tool shapes the id-lifecycle tests need.
///
/// - `quick` answers at once, emitting one progress notification when asked to.
/// - `slow` emits progress, then waits `gate` before emitting a second one and
///   answering — long enough to hold its id while a second request arrives.
/// - `hang` sleeps for a minute and HONOURS cancellation, which is how a real handler
///   behaves when the client presses Esc.
/// - `self-cancel` throws `CancellationError` on its own, the other cancellation trigger.
///
/// Every progress notification names the request it came from in its `message`, so a
/// test can tell whose progress reached which stream.
private func lifecycleTransport(
    gate: Duration = .milliseconds(300), probe: HandlerProbe? = nil
) async throws -> (StatelessHTTPServerTransport, Server) {
    let transport = StatelessHTTPServerTransport()
    let server = Server(
        name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: true)))
    try await server.start(transport: transport)
    await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }
    await server.withMethodHandler(CallTool.self) { [server] params in
        let token = params._meta?.progressToken
        let from = Server.currentHandlerContext.map { "\($0.id)" } ?? "?"
        func progress(_ value: Double) async throws {
            guard let token else { return }
            try await server.notify(
                ProgressNotification.message(
                    .init(progressToken: token, progress: value, total: 2, message: from)))
        }
        switch params.name {
        case "slow":
            try await progress(1)
            try await Task.sleep(for: gate)
            try await progress(2)
        case "hang":
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                await probe?.recordCancelled()
                throw error
            }
        case "whoami":
            // Read the context first, then stay in flight long enough to overlap
            // another caller's request.
            let caller = Server.currentHandlerContext?.httpContext?
                .header(HTTPHeaderName.authorization) ?? "none"
            try await Task.sleep(for: .milliseconds(200))
            return .init(content: [.text(text: caller, annotations: nil, _meta: nil)], isError: false)
        case "echo-arguments":
            let arguments = try JSONEncoder().encode(params.arguments ?? [:])
            return .init(
                content: [.text(text: String(decoding: arguments, as: UTF8.self), annotations: nil, _meta: nil)],
                isError: false)
        case "self-cancel":
            throw CancellationError()
        default:
            try await progress(1)
        }
        return .init(content: [.text(text: params.name, annotations: nil, _meta: nil)], isError: false)
    }
    return (transport, server)
}

/// Which handlers saw their task cancelled.
private actor HandlerProbe {
    private(set) var cancellations = 0
    func recordCancelled() { cancellations += 1 }
}

/// The text of the first content block of a `tools/call` result.
private func resultText(_ response: HTTPResponse) -> String? {
    guard let data = response.bodyData,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let result = json["result"] as? [String: Any],
        let content = result["content"] as? [[String: Any]]
    else { return nil }
    return content.first?["text"] as? String
}

private func isProgress(_ message: [String: Any]) -> Bool {
    message["method"] as? String == ProgressNotification.name
}

/// A well-formed request body with its id (and optional extras) spelled exactly as
/// given, for the tests where the spelling IS the subject.
private func rawBody(
    id: String, method: String = "tools/list", params: String = "", meta: String = ""
) -> Data {
    let envelope =
        #""io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}"#
    let metaMembers = meta.isEmpty ? envelope : envelope + "," + meta
    let paramMembers = params.isEmpty ? "" : params + ","
    return Data(
        #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{\#(paramMembers)"_meta":{\#(metaMembers)}}}"#
            .utf8)
}

/// The JSON-RPC error a cancelled request is answered with: always the same, never
/// exception text (signed ruling C1).
private func expectCancelledAnswer(_ response: HTTPResponse?, id: Int, _ note: String = "") {
    #expect(response?.statusCode == 200, "a cancelled call answers 200 \(note)")
    let error = response.flatMap(errorObject)
    #expect(error?["code"] as? Int == -32800, "the fixed cancellation code \(note)")
    #expect(error?["message"] as? String == "Request cancelled", "the fixed message \(note)")
    #expect(response.flatMap(responseID) as? Int == id, "correlatable \(note)")
}

/// A request id is free again the moment its exchange ends — however it ends.
///
/// Every test here reuses an id SEQUENTIALLY, which is ordinary client behaviour: each
/// Claude Code session counts from 0, and every Claude Code `tools/call` carries
/// `progressToken = id`. Fork `.1` leaked the id on every exit except a plain JSON
/// response, so the second session's calls were refused with 409 until restart.
@Suite("MCP 2026-07-28 HTTP transport: every exit frees the id")
struct HTTPTransportIDLifecycleTests {
    @Test("A progress-token request frees its id once its stream completes", .timeLimit(.minutes(1)))
    func testProgressIDReusableAfterCompletion() async throws {
        let (transport, server) = try await lifecycleTransport()

        for round in 1...2 {
            let response = await transport.handleRequest(call("quick", id: 7, progressToken: 7))
            #expect(response.statusCode == 200, "round \(round)")
            let messages = await drain(response)
            #expect(messages?.contains(where: isProgress) == true, "round \(round)")
            #expect(messages?.last?["id"] as? Int == 7, "round \(round)")
        }
        // The plain JSON path shares the same id space.
        let plain = await transport.handleRequest(post(body(id: 7)))
        #expect(plain.statusCode == 200)

        await server.stop()
    }

    /// No `Server` here: the test plays the server side by hand, so it asserts what the
    /// transport does when a listen ends and nothing about WHEN the Server's listen
    /// handler answers. (Today it answers right after the ack, which ends every listen
    /// stream at once — a separate defect this test must not lock in.)
    @Test("A listen releases its exchange and its caller's request once its stream ends", .timeLimit(.minutes(1)))
    func testListenReleasedWhenStreamEnds() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        var incoming = await transport.receive().makeAsyncIterator()

        // Graceful teardown: the server answers the listen request.
        let tornDown = await transport.handleRequest(
            post(body(id: 5, method: "subscriptions/listen", params: ["notifications": [:] as [String: Any]]),
                 method: "subscriptions/listen", extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        #expect(tornDown.statusCode == 200)
        let minted = try #require(try await nextIncoming(&incoming)?["id"] as? String)
        #expect(
            await transport.httpRequestContext(for: .string(minted))?.header(HTTPHeaderName.authorization)
                == "Bearer alice-token")
        try await transport.send(
            Data(#"{"id":"\#(minted)","jsonrpc":"2.0","result":{"resultType":"complete"}}"#.utf8))
        #expect(await drain(tornDown)?.last?["id"] as? Int == 5)
        #expect(
            await transport.httpRequestContext(for: .string(minted)) == nil,
            "a finished listen must not keep its caller's request (and Authorization header)")

        // Close: the client went away.
        let closed = await transport.handleRequest(listen(id: 5))
        #expect(closed.statusCode == 200)
        let again = try #require(try await nextIncoming(&incoming)?["id"] as? String)
        #expect(again != minted, "a minted id is never reused")
        await transport.closeListenStream(requestID: "5")
        #expect(await drain(closed) != nil)
        #expect(await transport.httpRequestContext(for: .string(again)) == nil)
        // The Server side is told, so a handler still running for it is cancelled.
        #expect(try await nextIncoming(&incoming)?["method"] as? String == CancelledNotification.name)

        await transport.disconnect()
    }

    /// Fix B: an id in flight blocks nobody. Forks `.1` and `.2` refused (409) a
    /// request whose id another exchange held — every second Claude Code session in
    /// flight at once — and `.1` let a listen through that overwrote the holder's
    /// HTTP context.
    @Test("An id in flight never blocks another request with the same id, on any entry point", .timeLimit(.minutes(1)))
    func testHeldIDBlocksNobody() async throws {
        let (transport, server) = try await lifecycleTransport()

        let parked = Task {
            await transport.handleRequest(
                call("whoami", id: 3, extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        }
        try await Task.sleep(for: .milliseconds(50))
        let listenSameID = await transport.handleRequest(listen(id: 3))
        #expect(listenSameID.statusCode == 200)
        let progressSameID = await transport.handleRequest(call("quick", id: 3, progressToken: 3))
        #expect(progressSameID.statusCode == 200)
        #expect(await drain(progressSameID)?.last?["id"] as? Int == 3)

        let alice = await parked.value
        #expect(alice.statusCode == 200)
        #expect(resultText(alice) == "Bearer alice-token")
        _ = await drain(listenSameID, within: .seconds(1))

        await server.stop()
    }

    /// The token twin. Every Claude Code session sends `progressToken = id`, so two
    /// sessions in flight share tokens as well as ids. Keyed on the client's token, the
    /// second route displaced the first and the first caller's progress reached the
    /// second caller; `.2` refused the second caller instead.
    @Test("Two callers with the same progress token each receive exactly their own progress", .timeLimit(.minutes(1)))
    func testSharedProgressTokenNeverCrosses() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(300))

        let first = await transport.handleRequest(call("slow", id: 1, progressToken: "T"))
        try await Task.sleep(for: .milliseconds(50))
        let second = await transport.handleRequest(call("slow", id: 2, progressToken: "T"))
        #expect(first.statusCode == 200)
        #expect(second.statusCode == 200)

        async let firstMessages = drain(first)
        async let secondMessages = drain(second)
        for (messages, id) in await [(firstMessages, 1), (secondMessages, 2)] {
            let progress = messages?.filter(isProgress) ?? []
            #expect(progress.count == 2, "caller \(id) gets exactly its own two progress frames")
            #expect(
                progress.allSatisfy { ($0["params"] as? [String: Any])?["progressToken"] as? String == "T" },
                "the token comes back as the caller sent it")
            #expect(messages?.last?["id"] as? Int == id)
        }

        await server.stop()
    }

    @Test("A progress token that is not a string or an integer is refused", .timeLimit(.minutes(1)))
    func testNonPlainProgressTokenRefused() async throws {
        let (transport, server) = try await lifecycleTransport()

        // `1.0`, `1e2` and `-0` are numbers but not integer literals: a reader that
        // turns them into 1, 100 and 0 keys them as another caller's real token.
        for token in ["true", "false", "0.5", "null", #"{"x":1}"#, "1.0", "1e2", "-0"] {
            let request = post(
                rawBody(
                    id: "1", method: "tools/call", params: #""name":"quick","arguments":{}"#,
                    meta: #""progressToken":\#(token)"#),
                method: "tools/call", name: "quick")
            let response = await within(.seconds(5)) { await transport.handleRequest(request) }
            #expect(response?.statusCode == 400, "progressToken \(token) must be refused")
        }
        // `true` must not have taken token (or id) 1 from anyone.
        let plain = await transport.handleRequest(call("quick", id: 1, progressToken: 1))
        #expect(plain.statusCode == 200)
        #expect(await drain(plain)?.contains(where: isProgress) == true)

        await server.stop()
    }

    /// Signed ruling C1: a cancelled JSON call ends with one fixed answer, HTTP 200 and
    /// a JSON-RPC error, never exception text. Claude Code's Esc does not abort the
    /// POST, so this is what it actually receives.
    @Test("A cancelled JSON call answers 200 with the fixed cancellation error", .timeLimit(.minutes(1)))
    func testCancelledJSONAnswer() async throws {
        let (transport, server) = try await lifecycleTransport()

        let original = Task { await transport.handleRequest(call("hang", id: 9)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.handleRequest(cancel(9)).statusCode == 202)
        expectCancelledAnswer(await within(.seconds(5)) { await original.value }, id: 9)

        await server.stop()
    }

    /// The other cancellation trigger: a handler that throws `CancellationError` on its
    /// own, with no client cancel at all. On `.1` it hung exactly like a client cancel.
    @Test("A handler that cancels itself ends its exchange and frees its id", .timeLimit(.minutes(1)))
    func testSelfCancelFreesID() async throws {
        let (transport, server) = try await lifecycleTransport()

        let json = await within(.seconds(5)) { await transport.handleRequest(call("self-cancel", id: 13)) }
        expectCancelledAnswer(json, id: 13, "(JSON)")
        #expect(await transport.handleRequest(call("quick", id: 13)).statusCode == 200)

        let stream = await transport.handleRequest(call("self-cancel", id: 14, progressToken: 14))
        #expect(stream.statusCode == 200)
        #expect(await drain(stream) != nil, "the self-cancelled stream must end")
        let reuse = await transport.handleRequest(call("quick", id: 14, progressToken: 14))
        #expect(reuse.statusCode == 200)
        _ = await drain(reuse)

        await server.stop()
    }

    @Test("A cancelled JSON request returns instead of hanging, and frees its id", .timeLimit(.minutes(1)))
    func testCancelledJSONRequestFreesID() async throws {
        let (transport, server) = try await lifecycleTransport()

        let original = Task { await transport.handleRequest(call("hang", id: 9)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.handleRequest(cancel(9)).statusCode == 202)

        let ended = await within(.seconds(5)) { await original.value }
        #expect(ended != nil, "the cancelled exchange must return, not park forever")

        let reuse = await transport.handleRequest(call("quick", id: 9))
        #expect(reuse.statusCode == 200)

        await server.stop()
    }

    @Test("A cancelled progress request ends its stream, and frees its id", .timeLimit(.minutes(1)))
    func testCancelledProgressRequestFreesID() async throws {
        let (transport, server) = try await lifecycleTransport()

        let stream = await transport.handleRequest(call("hang", id: 11, progressToken: 11))
        #expect(stream.statusCode == 200)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.handleRequest(cancel(11)).statusCode == 202)
        #expect(await drain(stream) != nil, "the cancelled stream must end")

        let reuse = await transport.handleRequest(call("quick", id: 11, progressToken: 11))
        #expect(reuse.statusCode == 200)
        _ = await drain(reuse)

        await server.stop()
    }

    /// A notification tagged with a listen's subscription id can arrive after that
    /// stream closed — a consumer that looked the id up just before. It must never reach
    /// a progress stream: the stream kinds differ, and a minted id is never handed out
    /// again.
    @Test("A subscription-tagged notification never reaches a progress stream", .timeLimit(.minutes(1)))
    func testSubscriptionNotificationNeverOnProgressStream() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(500))

        // Let the Server finish acknowledging listen 7, then end the stream explicitly
        // — whether or not it already ended itself.
        let subscription = await transport.handleRequest(listen(id: 7))
        _ = await drain(subscription, within: .seconds(1))
        await transport.closeListenStream(requestID: "7")
        let stale = "exchange-stale-subscription"

        let progress = await transport.handleRequest(call("slow", id: 7, progressToken: 7))
        #expect(progress.statusCode == 200)
        try await Task.sleep(for: .milliseconds(100))
        try await transport.send(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":"\#(stale)"}}}"#
                    .utf8))

        let messages = await drain(progress)
        #expect(messages != nil)
        #expect(
            messages?.contains(where: { $0["method"] as? String == ToolListChangedNotification.name })
                == false)

        await server.stop()
    }

    /// The transport and the Server must agree on what a request's id IS. Fork `.1`
    /// read `true` as 1, while the Server refused it and never answered: the exchange
    /// parked forever and id 1 was refused for every caller until restart.
    @Test("A request id that is not a string or an integer is refused, and poisons nothing", .timeLimit(.minutes(1)))
    func testNonPlainIDsRefused() async throws {
        let (transport, server) = try await lifecycleTransport()

        for odd in ["true", "false", "null", "7.0", "7.5", "1e2", "1E0", "-0", "9223372036854775808", #"{"nested":1}"#] {
            let request = post(rawBody(id: odd))
            let response = await within(.seconds(5)) { await transport.handleRequest(request) }
            #expect(response?.statusCode == 400, "id \(odd) must be refused, not parked")
        }
        for plain in ["0", "1", "7", "-3", "\(Int.max)", #""abc""#, #""7.0""#] {
            let response = await transport.handleRequest(post(rawBody(id: plain)))
            #expect(response.statusCode == 200, "id \(plain)")
        }

        await server.stop()
    }
}

// MARK: - Minted exchange ids (fix B)

/// The next message the transport handed to the server side — what a Server would
/// have decoded. For the tests that play the server by hand.
private func nextIncoming(
    _ messages: inout AsyncThrowingStream<Data, Swift.Error>.AsyncIterator
) async throws -> [String: Any]? {
    guard let data = try await messages.next() else { return nil }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
}

/// Whether `condition` holds within `limit`.
private func eventually(
    _ limit: Duration = .seconds(5), _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// The transport replaces every client's request id and progress token with an id it
/// mints, and restores the client's values on the way out. These tests pin both halves:
/// nothing a client sends can collide with another client, and nothing a client
/// receives looks any different from before.
@Suite("MCP 2026-07-28 HTTP transport: minted exchange ids")
struct HTTPTransportMintedIDTests {
    @Test("Two sessions that both count from 0 are served in parallel, every call 200", .timeLimit(.minutes(1)))
    func testParallelSessionsReusingIDs() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(200))

        await withTaskGroup(of: (Int?, Int, Int?).self) { group in
            for _ in 0..<2 {
                for id in 0..<3 {
                    group.addTask {
                        let response = await transport.handleRequest(call("slow", id: id, progressToken: id))
                        let answered = await drain(response)?.last?["id"] as? Int
                        return (response.statusCode, id, answered)
                    }
                }
            }
            for await (status, id, answered) in group {
                #expect(status == 200, "id \(id)")
                #expect(answered == id, "id \(id) comes back as \(String(describing: answered))")
            }
        }

        await server.stop()
    }

    /// The Server decodes a client's id and encodes it into the response. Restoring it
    /// must produce the same bytes, or every neutrality golden downstream moves.
    @Test("A client's id comes back exactly as the Server would have written it")
    func testRestoredIDBytesAreTheServers() async throws {
        let (transport, server) = try await servedTransport()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let spellings = [
            "9", "-3", "0", "9223372036854775807", #""abc""#, #""a\/b""#, #""\u0037""#, #""é""#,
            #""\u00e9""#, #""l\nb""#, #""""#, #""exchange-forged-1""#, #""\ud83d\ude00""#, #""a\"id\":9""#,
        ]
        for spelling in spellings {
            let clientID = try JSONDecoder().decode(ID.self, from: Data(spelling.utf8))
            let expected = Data(#"{"id":"#.utf8) + (try encoder.encode(clientID)) + Data(",".utf8)
            let response = await transport.handleRequest(post(rawBody(id: spelling)))
            #expect(response.statusCode == 200, "id \(spelling)")
            let body = response.bodyData ?? Data()
            #expect(
                body.starts(with: expected),
                "id \(spelling): \(String(decoding: body.prefix(60), as: UTF8.self))")
        }

        await server.stop()
    }

    /// Driven by hand, so every restore site is exercised even where the Server's own
    /// flow does not reach it today (a listen stream ends right after its ack).
    @Test("Every place the Server writes the minted id gets the client's value back, typed as sent", .timeLimit(.minutes(1)))
    func testEveryRestoreSite() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()
        var incoming = await transport.receive().makeAsyncIterator()

        // Progress: a NUMBER id and a NUMBER token, the way Claude Code sends them.
        let progressCall = await transport.handleRequest(call("quick", id: 42, progressToken: 42))
        let seen = try #require(try await nextIncoming(&incoming))
        let minted = try #require(seen["id"] as? String)
        let seenToken =
            ((seen["params"] as? [String: Any])?["_meta"] as? [String: Any])?["progressToken"] as? String
        #expect(seenToken == minted, "the Server sees the minted id as the token too")
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1,"progressToken":"\#(minted)"}}"#.utf8))
        try await transport.send(
            Data(#"{"id":"\#(minted)","jsonrpc":"2.0","result":{"content":[],"resultType":"complete"}}"#.utf8))
        let frames = try #require(await drain(progressCall))
        #expect((frames.first?["params"] as? [String: Any])?["progressToken"] as? Int == 42)
        #expect(frames.last?["id"] as? Int == 42)

        // Listen: a STRING id. The ack, a notification on the stream, and the result.
        let subscription = await transport.handleRequest(listen(id: "sub-1"))
        let listenMinted = try #require(try await nextIncoming(&incoming)?["id"] as? String)
        let tag = #""_meta":{"io.modelcontextprotocol/subscriptionId":"\#(listenMinted)"}"#
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{\#(tag),"notifications":{}}}"#.utf8))
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{\#(tag)}}"#.utf8))
        try await transport.send(
            Data(#"{"id":"\#(listenMinted)","jsonrpc":"2.0","result":{\#(tag),"resultType":"complete"}}"#.utf8))
        let listenFrames = try #require(await drain(subscription))
        #expect(listenFrames.count == 3)
        for frame in listenFrames {
            let container = (frame["params"] ?? frame["result"]) as? [String: Any]
            #expect(
                (container?["_meta"] as? [String: Any])?["io.modelcontextprotocol/subscriptionId"] as? String
                    == "sub-1")
        }
        #expect(listenFrames.last?["id"] as? String == "sub-1")

        await transport.disconnect()
    }

    /// Each listen gets a fresh minted id, so no later listen overwrites an earlier
    /// entry: the Server must forget a listen when its request ends, or every listen a
    /// client ever opened stays registered for good.
    @Test("Listens never accumulate in the Server once their requests end", .timeLimit(.minutes(1)))
    func testListensDoNotAccumulate() async throws {
        let (transport, server) = try await lifecycleTransport()

        for _ in 0..<20 {
            let response = await transport.handleRequest(listen(id: 1))
            #expect(response.statusCode == 200)
            _ = await drain(response, within: .seconds(1))
        }
        #expect(
            await eventually { await server.listenStreams(admitting: ToolListChangedNotification.name).isEmpty },
            "the Server still remembers listens whose requests ended")

        await server.stop()
    }

    /// Only the top-level id and `params._meta.progressToken` are rewritten — never an
    /// `"id"` that merely appears inside the arguments or inside a string.
    @Test("Decoys inside arguments and strings reach the handler untouched", .timeLimit(.minutes(1)))
    func testDecoysUntouched() async throws {
        let (transport, server) = try await lifecycleTransport()

        let arguments = #"{"id":"x","nested":{"progressToken":7},"note":"\"id\":5, \"progressToken\":7"}"#
        let response = await transport.handleRequest(
            post(
                rawBody(
                    id: #""real""#, method: "tools/call",
                    params: #""name":"echo-arguments","arguments":\#(arguments)"#, meta: #""progressToken":42"#),
                method: "tools/call", name: "echo-arguments"))
        let messages = try #require(await drain(response))
        #expect(messages.last?["id"] as? String == "real")
        let result = messages.last?["result"] as? [String: Any]
        let echoed = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let sent = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? NSDictionary
        let received = try JSONSerialization.jsonObject(with: Data(echoed.utf8)) as? NSDictionary
        #expect(sent == received, "arguments arrive as sent: \(echoed)")

        await server.stop()
    }

    /// Foundation keeps the first of two equal keys and other parsers keep the last, so
    /// a duplicate is how two readers of one body come to disagree on its id.
    @Test("Duplicate keys and malformed tokens are refused before anything is parked", .timeLimit(.minutes(1)))
    func testAdversarialBodiesRefused() async throws {
        let (transport, server) = try await lifecycleTransport()

        let envelope =
            #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let bodies = [
            #"{"jsonrpc":"2.0","id":1,"id":2,"method":"tools/list","params":{\#(envelope)}}"#,
            #"{"jsonrpc":"2.0","id":1,"\u0069d":2,"method":"tools/list","params":{\#(envelope)}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","method":"tools/call","params":{\#(envelope)}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"x":1},"params":{\#(envelope)}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"progressToken":1,"progressToken":2}}}"#,
        ]
        for body in bodies {
            let request = post(Data(body.utf8))
            let response = await within(.seconds(5)) { await transport.handleRequest(request) }
            #expect(response?.statusCode == 400, "\(body)")
        }
        for token in ["0.5", "true", "null", #"{"t":1}"#] {
            let request = post(rawBody(id: "1", meta: #""progressToken":\#(token)"#))
            let response = await within(.seconds(5)) { await transport.handleRequest(request) }
            #expect(response?.statusCode == 400, "progressToken \(token)")
        }
        #expect(await transport.handleRequest(post(body(id: 1))).statusCode == 200)

        await server.stop()
    }

    /// A client's cancellation names the CLIENT's id. When two sessions both have that
    /// id in flight it is ambiguous, and the spec lets a server ignore a cancellation
    /// it cannot place. Cancelling both — or the wrong one — is what it must not do.
    @Test("A cancellation that names two requests in flight cancels neither", .timeLimit(.minutes(1)))
    func testAmbiguousCancellationIgnored() async throws {
        let probe = HandlerProbe()
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(500), probe: probe)

        async let first = transport.handleRequest(call("slow", id: 9))
        async let second = transport.handleRequest(call("slow", id: 9))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.handleRequest(cancel(9)).statusCode == 202)
        let (a, b) = await (first, second)

        #expect(resultText(a) == "slow")
        #expect(resultText(b) == "slow")

        await server.stop()
    }

    @Test("A cancellation that names exactly one request in flight cancels its handler", .timeLimit(.minutes(1)))
    func testUniqueCancellationCancelsHandler() async throws {
        let probe = HandlerProbe()
        let (transport, server) = try await lifecycleTransport(probe: probe)

        let original = Task { await transport.handleRequest(call("hang", id: 9)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.handleRequest(cancel(9)).statusCode == 202)
        #expect(await within(.seconds(5)) { await original.value } != nil)
        #expect(await eventually { await probe.cancellations == 1 })

        await server.stop()
    }

    /// The spec's disconnect rule — "a server MUST treat a client disconnect as
    /// cancellation of that request" — for an adapter that cancels the task serving an
    /// HTTP exchange when its connection closes.
    @Test("A client that goes away mid-request cancels its handler", .timeLimit(.minutes(1)))
    func testDisconnectCancelsJSONRequest() async throws {
        let probe = HandlerProbe()
        let (transport, server) = try await lifecycleTransport(probe: probe)

        let exchange = Task { await transport.handleRequest(call("hang", id: 5)) }
        try await Task.sleep(for: .milliseconds(100))
        exchange.cancel()

        let ended = await within(.seconds(5)) { await exchange.value }
        expectCancelledAnswer(ended, id: 5, "(disconnect)")
        #expect(await eventually { await probe.cancellations == 1 })
        #expect(await transport.handleRequest(call("quick", id: 5)).statusCode == 200)

        await server.stop()
    }

    @Test("A client that stops reading a progress stream cancels its handler", .timeLimit(.minutes(1)))
    func testDisconnectCancelsStreamedRequest() async throws {
        let probe = HandlerProbe()
        let (transport, server) = try await lifecycleTransport(probe: probe)

        let response = await transport.handleRequest(call("hang", id: 6, progressToken: 6))
        guard case .stream(let stream, _) = response else {
            Issue.record("a progress request must answer with a stream")
            return
        }
        let reader = Task { for try await _ in stream {} }
        try await Task.sleep(for: .milliseconds(100))
        reader.cancel()

        #expect(await eventually { await probe.cancellations == 1 })

        await server.stop()
    }
}

@Suite("MCP 2026-07-28 HTTP transport: result envelope")
struct HTTPTransportResultEnvelopeTests {
    @Test("Every result is stamped with resultType; list results also get cache fields")
    func testResultStamping() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0",
            capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: transport)
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }

        let response = await transport.handleRequest(post(body(id: 1)))
        #expect(response.statusCode == 200)
        let json =
            try JSONSerialization.jsonObject(with: response.bodyData!) as? [String: Any]
        let result = json?["result"] as? [String: Any]

        #expect(result?["resultType"] as? String == "complete")
        // `tools/list` is one of the six SEP-2549 cacheable operations, so both cache
        // fields are REQUIRED on it.
        #expect(result?["ttlMs"] as? Int == 0)
        #expect(result?["cacheScope"] as? String == "private")
        // serverInfo is a SHOULD on every response.
        let meta = result?["_meta"] as? [String: Any]
        let serverInfo = meta?["io.modelcontextprotocol/serverInfo"] as? [String: Any]
        #expect(serverInfo?["name"] as? String == "T")

        await server.stop()
    }

    @Test("tools/call gets resultType but NOT the cache fields")
    func testNonCacheableResultIsNotStampedWithCacheFields() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: transport)
        await server.withMethodHandler(CallTool.self) { _ in
            .init(content: [.text(text: "ok", annotations: nil, _meta: nil)], isError: false)
        }

        let response = await transport.handleRequest(
            post(
                body(id: 1, method: "tools/call", params: ["name": "add"]),
                method: "tools/call", name: "add"))
        let json =
            try JSONSerialization.jsonObject(with: response.bodyData!) as? [String: Any]
        let result = json?["result"] as? [String: Any]

        #expect(result?["resultType"] as? String == "complete")
        // Stamping these here would emit fields the schema does not define for
        // CallToolResult — a wire-schema failure, not a harmless extra.
        #expect(result?["ttlMs"] == nil)
        #expect(result?["cacheScope"] == nil)

        await server.stop()
    }

    @Test("A handler's cache hint reaches the wire")
    func testCacheHintFromHandler() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: transport)
        await server.withMethodHandler(ListTools.self) { _ in
            Server.currentHandlerContext?.cache.set(.shared(ttlMs: 60_000))
            return .init(tools: [])
        }

        let response = await transport.handleRequest(post(body(id: 1)))
        let json =
            try JSONSerialization.jsonObject(with: response.bodyData!) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        #expect(result?["ttlMs"] as? Int == 60_000)
        #expect(result?["cacheScope"] as? String == "public")

        await server.stop()
    }

    @Test("A negative TTL is clamped rather than emitted")
    func testNegativeTTLClamped() {
        // The schema constrains ttlMs to a non-negative integer, and a caller passing
        // -1 means "don't cache", not "crash" or "emit an invalid value".
        #expect(CacheHint(ttlMs: -1).ttlMs == 0)
        #expect(CacheHint.uncacheable.ttlMs == 0)
        #expect(CacheHint.uncacheable.cacheScope == .private)
    }

    @Test("resultType decodes back — an emit-only implementation is write-only")
    func testResultTypeIsDecodable() throws {
        // The failure this guards against is silent: a keyed container ignores unknown
        // keys, so without a `resultType` property an `input_required` result decodes
        // as a valid COMPLETE result with empty content — no throw, no log.
        let wire = Data(
            """
            {"content":[],"resultType":"input_required"}
            """.utf8)
        let decoded = try JSONDecoder().decode(CallTool.Result.self, from: wire)
        #expect(decoded.resultType == .inputRequired)

        // A result from a peer that omits it is treated as `complete`.
        let legacy = Data("""
            {"content":[]}
            """.utf8)
        #expect(try JSONDecoder().decode(CallTool.Result.self, from: legacy).resultType == .complete)
    }

    @Test("input_required is the wire spelling, not the Swift case name")
    func testResultTypeRawValue() {
        // A derived rawValue would be "inputRequired", which fails to decode against a
        // conformant peer and then falls back to `.complete` and mis-parses the body.
        #expect(ResultType.inputRequired.rawValue == "input_required")
        #expect(ResultType.complete.rawValue == "complete")
    }
}

// MARK: - Dispatch gating

@Suite("MCP 2026-07-28 HTTP transport: dispatch gating")
struct HTTPTransportDispatchTests {
    @Test("An unknown method is 404, not a 200 carrying an error")
    func testUnknownMethodIs404() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(name: "T", version: "1.0")
        try await server.start(transport: transport)

        let response = await transport.handleRequest(
            post(body(id: 1, method: "nonsense/method"), method: "nonsense/method"))
        #expect(response.statusCode == 404)
        #expect(errorObject(response)?["code"] as? Int == -32601)

        await server.stop()
    }

    @Test("A method whose capability was not advertised is 404 + -32601")
    func testUndeclaredCapabilityIs404() async throws {
        // This is what keeps `server/discover` honest: advertised capabilities and
        // dispatched methods are read from the same value, so they cannot drift apart.
        let transport = StatelessHTTPServerTransport()
        let server = Server(name: "T", version: "1.0", capabilities: .init())
        try await server.start(transport: transport)
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }

        let response = await transport.handleRequest(post(body(id: 1)))
        #expect(response.statusCode == 404)
        #expect(errorObject(response)?["code"] as? Int == -32601)

        await server.stop()
    }

    @Test("server/discover reports the supported revision and the real capabilities")
    func testDiscover() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0", instructions: "hello",
            capabilities: .init(tools: .init(listChanged: true)))
        try await server.start(transport: transport)

        let response = await transport.handleRequest(
            post(body(id: 1, method: "server/discover"), method: "server/discover"))
        #expect(response.statusCode == 200)
        let json =
            try JSONSerialization.jsonObject(with: response.bodyData!) as? [String: Any]
        let result = json?["result"] as? [String: Any]

        #expect(result?["supportedVersions"] as? [String] == ["2026-07-28"])
        #expect(result?["resultType"] as? String == "complete")
        #expect(result?["ttlMs"] as? Int != nil)
        #expect(result?["cacheScope"] as? String != nil)
        let capabilities = result?["capabilities"] as? [String: Any]
        #expect(capabilities?["tools"] != nil)
        #expect(capabilities?["prompts"] == nil)

        await server.stop()
    }

    @Test("A sent Mcp-Session-Id is ignored and never echoed")
    func testSessionHeaderIgnored() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0", capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: transport)
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }

        let response = await transport.handleRequest(
            post(body(id: 1), extra: ["Mcp-Session-Id": "leftover-from-2025"]))
        #expect(response.statusCode == 200)
        // Echoing it would tell a legacy client its session was accepted.
        #expect(response.headers["Mcp-Session-Id"] == nil)
        #expect(response.headers["MCP-Session-Id"] == nil)

        await server.stop()
    }
}

// MARK: - Subscriptions

@Suite("MCP 2026-07-28 HTTP transport: subscriptions/listen")
struct HTTPTransportSubscriptionTests
{
    @Test("A listen request gets an SSE response with buffering disabled")
    func testListenOpensStream() async throws {
        let transport = StatelessHTTPServerTransport()
        let server = Server(
            name: "T", version: "1.0",
            capabilities: .init(tools: .init(listChanged: true)))
        try await server.start(transport: transport)

        let response = await transport.handleRequest(
            post(
                body(
                    id: 1, method: "subscriptions/listen",
                    params: ["notifications": ["toolsListChanged": true]]),
                method: "subscriptions/listen"))

        guard case .stream = response else {
            #expect(Bool(false), "subscriptions/listen must answer with a stream")
            return
        }
        #expect(response.headers[HTTPHeaderName.contentType] == "text/event-stream")
        // Reverse proxies buffer by default, which would deliver a live notification
        // stream all at once at the end.
        #expect(response.headers[HTTPHeaderName.accelBuffering] == "no")

        await server.stop()
    }

    @Test("A filter admits only what it asked for, narrowed to what the server supports")
    func testFilterHonouring() {
        let asked = SubscriptionsListen.Filter(
            toolsListChanged: true, promptsListChanged: true, resourcesListChanged: true)

        // A server with no prompts omits promptsListChanged from the acknowledgement
        // rather than failing the request.
        let honoured = asked.honoured(
            given: .init(resources: .init(listChanged: false), tools: .init(listChanged: true)))
        #expect(honoured.toolsListChanged == true)
        #expect(honoured.promptsListChanged == nil)
        #expect(honoured.resourcesListChanged == nil)

        #expect(honoured.admits(notification: ToolListChangedNotification.name))
        #expect(!honoured.admits(notification: PromptListChangedNotification.name))
        // A type nobody can subscribe to is never carried on a listen stream.
        #expect(!honoured.admits(notification: LogMessageNotification.name))
    }
}
