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

@Suite("MCP 2026-07-28 HTTP transport: colliding in-flight ids")
struct HTTPTransportCollisionTests {
    /// Renamed and re-pointed from "…rejected with 400": the guard moved from the
    /// deleted stateful transport to this one, and the status is now **409 Conflict**,
    /// matching upstream PR #267. One hub must not answer identical client behaviour
    /// two different ways.
    @Test("A second request reusing an in-flight id is refused with 409")
    func testDuplicateInFlightIDRejected() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // Park the first exchange without answering it, so the id stays in flight.
        let first = Task { await transport.handleRequest(post(body(id: 7))) }
        // Let the first request register its waiter before the second arrives.
        try await Task.sleep(for: .milliseconds(50))

        let second = await transport.handleRequest(post(body(id: 7)))
        #expect(second.statusCode == 409)
        let error = errorObject(second)
        #expect(error?["code"] as? Int == -32600)
        // The refusal must be correlatable: this is the exchange the client has to
        // retry under a different id.
        #expect(responseID(second) as? Int == 7)

        first.cancel()
        await transport.disconnect()
    }

    /// Why the guard is not merely tidiness.
    ///
    /// `httpRequestContexts` is keyed on the same client-chosen id, and a handler reads
    /// it through `Server.currentHandlerContext`. Without the guard, a colliding id
    /// overwrites the entry and one caller's handler reads ANOTHER caller's HTTP
    /// request — including its `Authorization` header.
    @Test("The HTTP context of an in-flight request is never overwritten by a collision")
    func testHTTPContextNotOverwritten() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        let first = Task {
            await transport.handleRequest(
                post(body(id: 7), extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        }
        try await Task.sleep(for: .milliseconds(50))

        let context = await transport.httpRequestContext(for: .number(7))
        #expect(context?.header(HTTPHeaderName.authorization) == "Bearer alice-token")

        _ = await transport.handleRequest(
            post(body(id: 7), extra: [HTTPHeaderName.authorization: "Bearer bob-token"]))

        // Still alice's. If this ever reads bob's token, the guard has regressed and
        // the leak is live.
        let after = await transport.httpRequestContext(for: .number(7))
        #expect(after?.header(HTTPHeaderName.authorization) == "Bearer alice-token")

        first.cancel()
        await transport.disconnect()
    }

    @Test("An id is reusable once its exchange has completed")
    func testIDReusableAfterCompletion() async throws {
        // The guard is about CONCURRENT reuse. Sequential reuse is ordinary — most
        // clients start their id sequence at 1 on every connection — and refusing it
        // would break them.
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
private func lifecycleTransport(gate: Duration = .milliseconds(300)) async throws
    -> (StatelessHTTPServerTransport, Server)
{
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
            try await Task.sleep(for: .seconds(60))
        case "self-cancel":
            throw CancellationError()
        default:
            try await progress(1)
        }
        return .init(content: [.text(text: params.name, annotations: nil, _meta: nil)], isError: false)
    }
    return (transport, server)
}

private func isProgress(_ message: [String: Any]) -> Bool {
    message["method"] as? String == ProgressNotification.name
}

/// Which request a progress frame came from (the `message` the test tools stamp on it).
private func progressSource(_ message: [String: Any]) -> String? {
    (message["params"] as? [String: Any])?["message"] as? String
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
    @Test("A listen releases its id and its caller's request once its stream ends", .timeLimit(.minutes(1)))
    func testListenIDReleasedWhenStreamEnds() async throws {
        let transport = StatelessHTTPServerTransport()
        try await transport.connect()

        // Graceful teardown: the server answers the listen request.
        let tornDown = await transport.handleRequest(
            post(body(id: 5, method: "subscriptions/listen", params: ["notifications": [:] as [String: Any]]),
                 method: "subscriptions/listen", extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        #expect(tornDown.statusCode == 200)
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","id":5,"result":{"resultType":"complete","_meta":{}}}"#.utf8))
        #expect(await drain(tornDown) != nil)
        #expect(
            await transport.httpRequestContext(for: .number(5)) == nil,
            "a finished listen must not keep its caller's request (and Authorization header)")

        // Close: the client went away.
        let closed = await transport.handleRequest(listen(id: 5))
        #expect(closed.statusCode == 200)
        await transport.closeListenStream(requestID: "5")
        #expect(await drain(closed) != nil)
        #expect(await transport.httpRequestContext(for: .number(5)) == nil)

        await transport.disconnect()
    }

    /// One `isInFlight` for all three entry points. Fork `.1` let a listen through on an
    /// id a parked JSON request still held, overwriting that request's HTTP context —
    /// the credential-crossing class (#267) the guard exists to stop.
    @Test("An id held by any in-flight exchange is refused by every entry point", .timeLimit(.minutes(1)))
    func testHeldIDRefusedEverywhere() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .seconds(2))

        // A parked JSON request holds id 3.
        let parked = Task {
            await transport.handleRequest(
                call("slow", id: 3, extra: [HTTPHeaderName.authorization: "Bearer alice-token"]))
        }
        try await Task.sleep(for: .milliseconds(100))
        let listenOnJSON = await transport.handleRequest(listen(id: 3))
        #expect(listenOnJSON.statusCode == 409)
        let progressOnJSON = await transport.handleRequest(call("quick", id: 3, progressToken: "p3"))
        #expect(progressOnJSON.statusCode == 409)
        let context = await transport.httpRequestContext(for: .number(3))
        #expect(context?.header(HTTPHeaderName.authorization) == "Bearer alice-token")
        #expect(await parked.value.statusCode == 200)

        // An open progress stream holds id 4.
        let stream = await transport.handleRequest(call("slow", id: 4, progressToken: 4))
        #expect(stream.statusCode == 200)
        #expect(await transport.handleRequest(post(body(id: 4))).statusCode == 409)
        #expect(await transport.handleRequest(listen(id: 4)).statusCode == 409)
        #expect(await transport.handleRequest(call("quick", id: 4, progressToken: "p4")).statusCode == 409)
        _ = await drain(stream)

        await server.stop()
    }

    /// The token twin of the id guard. Keyed on the client's token alone, a second
    /// caller's route displaced the first, and one caller's progress reached the
    /// other's stream. Signed ruling C2: a token two requests share is unrouted for
    /// BOTH until both have finished — no new error status, and no progress crosses
    /// in either direction. Note "7" and 7 share a route key, as they share an id key.
    @Test("Two requests sharing a progress token both succeed, and neither receives the other's progress", .timeLimit(.minutes(1)))
    func testSharedProgressTokenUnrouted() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(500))

        let first = await transport.handleRequest(call("slow", id: 1, progressToken: "T"))
        #expect(first.statusCode == 200)
        try await Task.sleep(for: .milliseconds(100))

        let second = await transport.handleRequest(call("slow", id: 2, progressToken: "T"))
        #expect(second.statusCode == 200, "a shared token is no reason to refuse a request")

        async let firstMessages = drain(first)
        async let secondMessages = drain(second)
        let (a, b) = await (firstMessages, secondMessages)

        #expect(a?.last?["id"] as? Int == 1, "the first request still gets its own answer")
        #expect(b?.last?["id"] as? Int == 2, "the second request still gets its own answer")
        #expect(
            a?.filter(isProgress).allSatisfy { progressSource($0) == "1" } == true,
            "the first stream never carries the second request's progress")
        #expect(
            b?.filter(isProgress).allSatisfy { progressSource($0) == "2" } == true,
            "the second stream never carries the first request's progress")

        // Once both have finished, the token routes again.
        let again = await transport.handleRequest(call("quick", id: 3, progressToken: "T"))
        #expect(await drain(again)?.contains(where: isProgress) == true)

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

    /// Freeing ids makes a stale subscription id reachable from a progress stream. The
    /// Server never forgets a listen id, so a notification tagged with subscription 7
    /// must never reach a progress stream that happens to reuse id 7.
    @Test("A subscription-tagged notification never reaches a progress stream", .timeLimit(.minutes(1)))
    func testSubscriptionNotificationNeverOnProgressStream() async throws {
        let (transport, server) = try await lifecycleTransport(gate: .milliseconds(500))

        // Let the Server finish acknowledging listen 7 (it remembers the id from then
        // on), then end the stream explicitly — whether or not it already ended itself.
        let subscription = await transport.handleRequest(listen(id: 7))
        _ = await drain(subscription, within: .seconds(1))
        await transport.closeListenStream(requestID: "7")

        let progress = await transport.handleRequest(call("slow", id: 7, progressToken: "p7"))
        #expect(progress.statusCode == 200)
        try await Task.sleep(for: .milliseconds(100))
        try await transport.send(
            Data(
                #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":7}}}"#
                    .utf8))

        let messages = await drain(progress)
        #expect(messages != nil)
        #expect(
            messages?.contains(where: { $0["method"] as? String == ToolListChangedNotification.name })
                == false)

        await server.stop()
    }

    /// The transport keys an id by reading it one way and the Server decodes it
    /// another. Fork `.1` read `true` as 1, while the Server refused it and never
    /// answered: the exchange parked forever and id 1 was refused for every caller until
    /// restart. Signed ruling 0: every id that is not a string or an integer answers 400.
    @Test("A request id that is not a string or an integer is refused, and poisons nothing", .timeLimit(.minutes(1)))
    func testNonPlainIDsRefused() async throws {
        let (transport, server) = try await lifecycleTransport()

        // `7.0`, `1e2`, `1E0` and `-0` read as integers through `as? Int`, but they are
        // not integer literals: "any non-string non-integer id answers 400" (record owner).
        for odd in ["true", "false", "null", "7.5", #"{"nested":1}"#, "7.0", "1e2", "1E0", "-0"] {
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

// MARK: - Result envelope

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
