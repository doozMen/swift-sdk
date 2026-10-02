import Foundation
import Logging

/// The MCP 2026-07-28 Streamable HTTP server transport.
///
/// This revision removed the session plane wholesale — no `Mcp-Session-Id`, no
/// `initialize` handshake, no standalone GET stream, no `Last-Event-ID` resumability.
/// What is left is deliberately small: **POST only**, one JSON response per request,
/// and one long-lived SSE response for `subscriptions/listen`.
///
/// The name is kept for source compatibility with the consumers that construct it
/// (`StatelessHTTPServerTransport(logger:)`); "stateless" is no longer a mode choice,
/// it is the only shape the protocol has.
///
/// ## Usage
///
/// ```swift
/// let transport = StatelessHTTPServerTransport()
/// try await server.start(transport: transport)
///
/// // In your HTTP framework handler:
/// let response = await transport.handleRequest(httpRequest)
/// ```
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http
public actor StatelessHTTPServerTransport: Transport, HTTPContextProviding {
    public nonisolated let logger: Logger

    // MARK: - Dependencies

    private let validationPipeline: any HTTPRequestValidationPipeline

    // MARK: - State

    private var terminated = false
    private var started = false

    // MARK: - Incoming message stream (client → server)

    private let incomingStream: AsyncThrowingStream<Data, Swift.Error>
    private let incomingContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    // MARK: - Per-request state, keyed by client-chosen JSON-RPC id

    /// Request id → the continuation the HTTP handler is parked on.
    private var responseWaiters: [String: CheckedContinuation<Data, any Error>] = [:]

    /// Request id → the originating HTTP request, surfaced to handlers via
    /// ``Server/currentHandlerContext``.
    private var httpRequestContexts: [String: HTTPRequest] = [:]

    /// An open SSE response stream, and what it was opened for.
    ///
    /// Two kinds of request get one: a `subscriptions/listen` (which never ends until
    /// the server tears it down) and any request that asked for progress (which ends
    /// with its own final response). Both are keyed the same way because both deliver
    /// their response — if they have one — on the stream rather than as a JSON body.
    ///
    /// The kind is what keeps them apart once ids are reused. `Server` remembers every
    /// listen id it has acknowledged, so a notification tagged with subscription 7 can
    /// arrive long after that stream closed — and by then id 7 may belong to another
    /// caller's progress stream.
    private struct OpenStream {
        enum Kind { case listen, progress }
        let kind: Kind
        let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    }

    /// Request id → its open SSE response stream.
    private var openStreams: [String: OpenStream] = [:]

    /// Progress token → the request id whose stream its notifications belong on.
    ///
    /// The token is chosen by the client and is opaque; the server just has to send
    /// notifications carrying it back to the exchange that asked. Without this map a
    /// progress notification has no addressable destination in a POST-only protocol
    /// and is silently dropped — which is what made `tools-call-with-progress` fail.
    ///
    /// A token is a string key, so `"7"` and `7` share a route exactly as they share an
    /// id key.
    ///
    /// Two requests in flight can carry the same token: every Claude Code session sends
    /// `progressToken = id` and counts from 0. A token then names no single exchange,
    /// so it routes nowhere until every request holding it has finished — neither
    /// caller receives the other's progress, and neither is refused (signed ruling C2).
    private enum ProgressRoute {
        case routed(String)
        case shared(Set<String>)
    }

    /// Progress token → where its notifications go.
    private var progressRoutes: [String: ProgressRoute] = [:]

    // MARK: - Init

    /// Creates a new MCP 2026-07-28 HTTP server transport.
    ///
    /// - Parameters:
    ///   - validationPipeline: Custom validation pipeline. If `nil`, uses the set this
    ///     revision requires: origin (localhost), Accept, Content-Type, protocol
    ///     version pinning, header mirroring, and the per-request `_meta` envelope.
    ///   - logger: Optional logger. If `nil`, a no-op logger is used.
    public init(
        validationPipeline: (any HTTPRequestValidationPipeline)? = nil,
        logger: Logger? = nil
    ) {
        self.validationPipeline = validationPipeline
            ?? StandardValidationPipeline(validators: [
                // Origin first: a cross-origin caller learns nothing about the payload
                // it sent, because nothing else has looked at it yet.
                OriginValidator.localhost(),
                AcceptHeaderValidator(mode: .jsonOnly),
                ContentTypeValidator(),
                // Removed methods AFTER Origin but BEFORE `_meta`. Both halves of that
                // position matter and neither is obvious:
                //   * after Origin, because "Servers MUST validate the Origin header on
                //     all incoming connections" has no carve-out for methods the server
                //     has retired. Refusing a removed method first would let a
                //     cross-origin caller get a 404 where the spec mandates 403.
                //   * before `_meta`, because a genuinely legacy client sends
                //     `initialize` with no `_meta` envelope at all, and validating that
                //     first answers `-32602 _meta is required` — true, but useless.
                //     "That method no longer exists, here is what I speak" is the answer
                //     it can act on.
                RemovedMethodValidator(),
                // `_meta` before the version pin, deliberately. When the
                // MCP-Protocol-Version header and `_meta`'s protocolVersion disagree,
                // the spec's answer is HeaderMismatch (-32020) — the request
                // contradicts itself. Pinning first would instead report -32022
                // "unsupported version" about a version the client never claimed to be
                // speaking, which tells it to retry with a different version and does
                // not mention the header it actually got wrong.
                RequestMetaValidator(),
                ProtocolVersionValidator(),
                HeaderMirrorValidator(),
            ])
        self.logger = logger ?? Logger(
            label: "mcp.transport.http.server",
            factory: { _ in SwiftLogNoOpLogHandler() }
        )

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.incomingStream = stream
        self.incomingContinuation = continuation
    }

    // MARK: - Transport Conformance

    public func connect() async throws {
        guard !started else {
            throw MCPError.internalError("Transport already started")
        }
        started = true
        logger.debug("MCP \(Version.current) HTTP server transport started")
    }

    public func disconnect() async {
        await terminate()
    }

    /// Routes an outgoing server message to whoever is waiting for it.
    ///
    /// - A response goes to the parked HTTP exchange with the matching id.
    /// - A notification tagged with `_meta["io.modelcontextprotocol/subscriptionId"]`
    ///   goes to that `subscriptions/listen` stream.
    /// - An untagged notification is dropped. There is no untargeted channel in this
    ///   revision, and broadcasting it to every open stream would violate the
    ///   subscription filter each of those streams asked for.
    public func send(_ data: Data) async throws {
        guard !terminated else {
            throw MCPError.connectionClosed
        }

        guard let kind = JSONRPCMessageKind(data: data) else {
            logger.warning("Could not classify outgoing message for routing")
            return
        }

        switch kind {
        case .response(let id):
            // The answer ends its exchange, whichever shape the exchange took: the final
            // frame of a progress stream, the graceful teardown of a listen stream, or a
            // parked JSON body. Then the id is retired HERE, by the code that ends the
            // exchange — never by the parked handler after its await returns, because by
            // then a newer request may already be using the same id.
            if let stream = openStreams[id] {
                stream.continuation.yield(sseFrame(data))
            } else if let continuation = responseWaiters.removeValue(forKey: id) {
                continuation.resume(returning: data)
            } else {
                logger.debug(
                    "No waiter for response, may have timed out",
                    metadata: ["requestID": "\(id)"]
                )
                return
            }
            retire(id)

        case .notification(let method):
            // Two ways a notification is addressed in a POST-only protocol: it names a
            // subscription stream, or it carries the progress token of a request whose
            // stream is still open. Anything else has nowhere to go.
            //
            // A subscription-tagged notification only ever reaches a LISTEN stream. Ids
            // are free again once their exchange ends, so the stream now open under a
            // stale subscription id can be another caller's progress stream.
            let target: String?
            let stream: OpenStream?
            if let subscription = Self.subscriptionID(of: data) {
                target = subscription
                stream = openStreams[subscription].flatMap { $0.kind == .listen ? $0 : nil }
            } else {
                if case .routed(let id)? = Self.progressToken(of: data).flatMap({ progressRoutes[$0] }) {
                    target = id
                } else {
                    target = nil
                }
                stream = target.flatMap { openStreams[$0] }
            }
            guard let target else {
                logger.debug(
                    "Untargeted notification dropped: this revision has no standalone stream",
                    metadata: ["method": "\(method)"]
                )
                return
            }
            guard let stream else {
                logger.debug(
                    "Notification for a closed subscription dropped",
                    metadata: ["method": "\(method)", "subscriptionID": "\(target)"]
                )
                return
            }
            stream.continuation.yield(sseFrame(data))

        case .request(_, let method):
            // Server-initiated requests do not exist in this revision — `ServerRequest`
            // was removed from the schema. A server that needs input from the client
            // returns an `InputRequiredResult` instead (SEP-2322).
            logger.warning(
                """
                Server-initiated request dropped: MCP \(Version.current) has no                 server-to-client requests. Return an InputRequiredResult instead.
                """,
                metadata: ["method": "\(method)"]
            )
        }
    }

    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        incomingStream
    }

    // MARK: - HTTP Request Handler

    /// Handles an incoming HTTP request from the framework adapter.
    ///
    /// POST is the only method this revision defines. GET and DELETE served the
    /// standalone stream and session teardown, both of which are gone.
    public func handleRequest(_ request: HTTPRequest) async -> HTTPResponse {
        if terminated {
            return .error(
                statusCode: 404,
                .invalidRequest("Not Found: Transport has been terminated")
            )
        }

        switch request.method.uppercased() {
        case "POST":
            return await handlePost(request)
        default:
            return .error(
                statusCode: 405,
                .invalidRequest("Method Not Allowed: MCP \(Version.current) is POST-only"),
                extraHeaders: [HTTPHeaderName.allow: "POST"]
            )
        }
    }

    // MARK: - POST Handler

    private func handlePost(_ request: HTTPRequest) async -> HTTPResponse {
        guard let body = request.body, !body.isEmpty else {
            return .error(statusCode: 400, .parseError("Empty request body"))
        }

        guard let messageKind = JSONRPCMessageKind(data: body) else {
            return .error(statusCode: 400, .parseError("Invalid JSON-RPC message"))
        }

        let envelope = RequestEnvelope(body)

        let context = HTTPValidationContext(
            httpMethod: "POST",
            requestID: envelope.id,
            method: envelope.method,
            params: envelope.params,
            supportedProtocolVersions: Version.supported
        )

        if let errorResponse = validationPipeline.validate(request, context: context) {
            return errorResponse
        }

        switch messageKind {
        case .notification:
            // The classifier calls a message whose id it cannot read (`7.5`, `null`, an
            // object) a notification. It is a malformed request: answering 202 would
            // leave its sender waiting for a response that never comes.
            if Self.hasIDMember(body) {
                return .error(
                    statusCode: 400,
                    .invalidRequest("a request id must be a string or an integer"))
            }
            // Yield to the server and acknowledge. A notification has no id, so there
            // is nothing to correlate and nothing to wait for.
            incomingContinuation.yield(body)
            return .accepted()

        case .response:
            incomingContinuation.yield(body)
            return .accepted()

        case .request(let id, let method):
            // Park only what the Server will answer, under the key it will answer to.
            // This classifier reads an id with `as? Int`, which takes `true` as 1; the
            // Server decodes with `ID`, which refuses it, handles the body as something
            // other than a request and never answers. The exchange then parks forever
            // and holds id 1 for every caller until restart. So both sides must agree on
            // the id, or the request is refused before anything is parked.
            //
            // Both decoders also read `7.0`, `1e2` and `-0` as integers, so the decoded id
            // cannot tell them from `7`, `100` and `0`. The id must be a string or an
            // integer literal AS WRITTEN (signed ruling 0: "any non-string non-integer id
            // answers 400").
            let written = WrittenJSON(body)
            guard let decoded = try? JSONDecoder().decode(AnyRequest.self, from: body),
                decoded.id.description == id,
                written.token(at: ["id"]).map(WrittenJSON.isPlain) == true
            else {
                return .error(
                    statusCode: 400,
                    .invalidRequest("a request id must be a string or an integer"))
            }
            // The same rule for a progress token, for the same reason: progress routes are
            // keyed on it, and `true` would key as "1" — another caller's real token.
            if Self.hasNonPlainProgressToken(decoded.params)
                || !written.tokensArePlain(at: [["params", "progressToken"], ["params", "_meta", "progressToken"]])
            {
                return .error(
                    statusCode: 400,
                    .invalidRequest("a progress token must be a string or an integer"),
                    id: decoded.id)
            }
            if method == SubscriptionsListen.name {
                return await openListenStream(body, requestID: id, request: request)
            }
            // A request that asked for progress gets an SSE response: the
            // notifications have to reach the caller BEFORE the final response, and a
            // single JSON body cannot carry anything that arrives first.
            if let token = envelope.progressToken {
                return await openProgressStream(
                    body, requestID: id, token: token, typedID: envelope.id, request: request)
            }
            return await handleJSONRPCRequest(
                body, requestID: id, typedID: envelope.id, request: request)
        }
    }

    private func handleJSONRPCRequest(
        _ body: Data,
        requestID: String,
        typedID: ID?,
        request: HTTPRequest
    ) async -> HTTPResponse {
        // THE GUARD THIS FORK EXISTS FOR.
        //
        // JSON-RPC ids are chosen by the client and this transport serves many clients
        // at once, so two concurrent POSTs carrying id 1 are ordinary. Both of the
        // dictionaries below are keyed on that id, and letting a second request
        // overwrite an entry causes two distinct failures:
        //
        //   * `responseWaiters` — the first exchange's continuation is displaced and
        //     never resumed. That HTTP request hangs until the client times out, and
        //     the continuation leaks. (upstream #254)
        //   * `httpRequestContexts` — a handler serving one caller then reads ANOTHER
        //     caller's HTTP request through `Server.currentHandlerContext`, including
        //     its `Authorization` header. That is a credential disclosure, not just a
        //     mix-up. (upstream #267)
        //
        // Removing the session plane made this MORE load-bearing, not less: ids used to
        // be scoped per session and now are not scoped at all. So the collision is
        // refused fail-closed. 409 Conflict matches upstream PR #267 rather than the
        // 400 this fork used on the retired stateful transport — one hub should not
        // answer identical client behaviour two different ways.
        if isInFlight(requestID) {
            return refuseCollidingID(requestID, typedID: typedID)
        }

        httpRequestContexts[requestID] = request
        incomingContinuation.yield(body)

        // Whoever resumes this continuation has already retired the id (see `retire`),
        // so nothing is cleaned up after the await: by the time it returns, a newer
        // request may own the same id, and removing "our" context would remove theirs.
        let responseData: Data
        do {
            responseData = try await withCheckedThrowingContinuation { continuation in
                responseWaiters[requestID] = continuation
            }
        } catch is CancellationError {
            // The server will never answer: its handler was cancelled, or the client
            // went away. The exchange still has to end with something correlatable.
            return Self.cancelledResponse(id: typedID)
        } catch {
            return .error(
                statusCode: 500,
                .internalError("Error processing request: \(error.localizedDescription)"),
                id: typedID
            )
        }

        // A `-32601` decided by dispatch — an unknown method, or one gated behind a
        // capability this server did not advertise — must carry HTTP 404, exactly like
        // the removed methods this transport refuses up front. Only the transport can
        // set the status, and it cannot know the method was unknown until the server
        // has answered, so the status is derived from the answer.
        if let status = Self.httpStatus(forErrorIn: responseData) {
            return .data(
                responseData,
                status: status,
                headers: [HTTPHeaderName.contentType: ContentType.json])
        }
        return .data(responseData, headers: [HTTPHeaderName.contentType: ContentType.json])
    }

    /// The JSON-RPC error code a cancelled request is answered with.
    ///
    /// MCP 2026-07-28 defines none; this is LSP's RequestCancelled. One constant, so the
    /// record owner's choice is a one-line change.
    static let cancelledCode = -32800

    /// The one answer a cancelled JSON request gets (signed ruling C1): HTTP 200 — the
    /// exchange itself succeeded — carrying a JSON-RPC error with a fixed code and the
    /// fixed message "Request cancelled", never exception text. Claude Code's Esc does
    /// not abort its POST, so this is what it receives.
    private static func cancelledResponse(id: ID?) -> HTTPResponse {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": cancelledCode, "message": "Request cancelled"],
            "id": id.map(\.jsonValue) ?? NSNull(),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        return .data(data, headers: [HTTPHeaderName.contentType: ContentType.json])
    }

    /// The HTTP status a JSON-RPC error body must be delivered with, or `nil` when 200
    /// is correct.
    ///
    /// Only the codes whose HTTP status the spec fixes are mapped. A handler's own
    /// `-32603` stays a 200 with an error body, because the HTTP exchange succeeded and
    /// the failure is the application's.
    private static func httpStatus(forErrorIn data: Data) -> Int? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = json["error"] as? [String: Any],
            let code = error["code"] as? Int
        else { return nil }
        switch code {
        case -32601: return 404
        case -32020, -32021, -32022: return 400
        default: return nil
        }
    }

    /// Opens the long-lived SSE response for a `subscriptions/listen` request.
    ///
    /// The stream is handed back immediately, before the handler has run: the
    /// acknowledgement the server sends is itself the first frame, and it cannot be
    /// delivered to a stream that does not exist yet.
    private func openListenStream(
        _ body: Data,
        requestID: String,
        request: HTTPRequest
    ) async -> HTTPResponse {
        // The same guard as every other entry point. Checking only `openStreams` here
        // let a listen through on an id a parked JSON request still held, overwriting
        // that request's HTTP context with this caller's.
        if isInFlight(requestID) {
            return refuseCollidingID(requestID, typedID: RequestEnvelope(body).id)
        }

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        openStreams[requestID] = OpenStream(kind: .listen, continuation: continuation)
        httpRequestContexts[requestID] = request
        incomingContinuation.yield(body)

        return .stream(
            stream,
            headers: [
                HTTPHeaderName.contentType: ContentType.sse,
                HTTPHeaderName.cacheControl: "no-cache",
                HTTPHeaderName.connection: "keep-alive",
                // Reverse proxies buffer response bodies by default, which turns a
                // live notification stream into one delivered all at once at the end.
                HTTPHeaderName.accelBuffering: "no",
            ]
        )
    }

    /// Opens an SSE response for a request that asked for progress notifications.
    ///
    /// Same collision guard as the JSON path: the stream is keyed on the client-chosen
    /// id, so a colliding id would displace an open stream and hang its exchange.
    ///
    /// A token another request in flight already holds is not refused: it stops
    /// routing for both (see `progressRoutes`). Overwriting the first route would hand
    /// the first caller's progress to the second caller's stream.
    private func openProgressStream(
        _ body: Data,
        requestID: String,
        token: String,
        typedID: ID?,
        request: HTTPRequest
    ) async -> HTTPResponse {
        if isInFlight(requestID) {
            return refuseCollidingID(requestID, typedID: typedID)
        }
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        openStreams[requestID] = OpenStream(kind: .progress, continuation: continuation)
        switch progressRoutes[token] {
        case nil:
            progressRoutes[token] = .routed(requestID)
        case .routed(let holder)?:
            logger.debug("A progress token is held by two requests; it routes nowhere until both finish")
            progressRoutes[token] = .shared([holder, requestID])
        case .shared(let holders)?:
            progressRoutes[token] = .shared(holders.union([requestID]))
        }
        httpRequestContexts[requestID] = request
        incomingContinuation.yield(body)

        return .stream(
            stream,
            headers: [
                HTTPHeaderName.contentType: ContentType.sse,
                HTTPHeaderName.cacheControl: "no-cache",
                HTTPHeaderName.connection: "keep-alive",
                HTTPHeaderName.accelBuffering: "no",
            ]
        )
    }

    /// Close an open subscription stream because its HTTP channel went away.
    ///
    /// The spec's cancellation rule — a server MUST treat a client disconnect as
    /// cancellation of that request — is why the framework adapter has to tell the
    /// transport about the disconnect rather than waiting for a write to fail.
    public func closeListenStream(requestID: String) {
        retire(requestID)
    }

    /// Abandon an in-flight request because its client disconnected.
    ///
    /// This frees the id while the server's handler may still be running. A handler
    /// that then answers late finds no exchange — unless a newer request has reused
    /// the id in between. Ids minted by the transport (fix B) close that window.
    public func cancelInFlight(requestID: String) {
        retire(requestID)
    }

    /// The server has finished `id` without answering it: its handler threw
    /// `CancellationError` after the client sent `notifications/cancelled`.
    ///
    /// Called only once the handler task has ended, never when the cancellation
    /// notification arrives. A handler that ignores cancellation and answers late
    /// would otherwise resume a newer request that reused the id.
    func abandon(_ id: ID) {
        retire(id.description)
    }

    // MARK: - In-flight bookkeeping

    /// Whether any exchange still holds `id`: a parked JSON request, an open stream,
    /// or an HTTP context a handler can still read. The one test every entry point uses.
    private func isInFlight(_ id: String) -> Bool {
        responseWaiters[id] != nil || openStreams[id] != nil || httpRequestContexts[id] != nil
    }

    /// Release everything held under `id`, ending its exchange if it is still open.
    ///
    /// The ONE exit every path goes through: a delivered response, a handler the
    /// server cancelled (``abandon(_:)``), a client that went away
    /// (``cancelInFlight(requestID:)``, ``closeListenStream(requestID:)``). Fork `.1`
    /// cleaned a different subset on each path and missed `httpRequestContexts` on the
    /// stream path, so every progress request kept its id — and its caller's
    /// `Authorization` header — until restart.
    private func retire(_ id: String) {
        openStreams.removeValue(forKey: id)?.continuation.finish()
        responseWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        httpRequestContexts.removeValue(forKey: id)
        for (token, route) in progressRoutes {
            switch route {
            case .routed(let holder) where holder == id:
                progressRoutes.removeValue(forKey: token)
            case .shared(var holders) where holders.contains(id):
                holders.remove(id)
                progressRoutes[token] = holders.isEmpty ? nil : .shared(holders)
            default:
                break
            }
        }
    }

    private func refuseCollidingID(_ requestID: String, typedID: ID?) -> HTTPResponse {
        logger.warning(
            "Refused a colliding in-flight JSON-RPC id",
            metadata: ["requestID": "\(requestID)"]
        )
        return .error(
            statusCode: 409,
            .invalidRequest(
                "Conflict: request id \(requestID) is already in flight; "
                    + "JSON-RPC request ids must be unique among a client's concurrent requests"),
            id: typedID
        )
    }

    // MARK: - HTTPContextProviding

    public func httpRequestContext(for id: ID) -> HTTPRequest? {
        httpRequestContexts[id.description]
    }

    // MARK: - Framing

    private func sseFrame(_ data: Data) -> Data {
        // No `id:` field: event ids existed to support `Last-Event-ID` replay, which
        // this revision removed. Emitting them would advertise resumability the server
        // cannot honour.
        var frame = Data("event: message\ndata: ".utf8)
        frame.append(data)
        frame.append(Data("\n\n".utf8))
        return frame
    }

    /// Whether a JSON-RPC object carries an `id` member at all, whatever its value.
    private static func hasIDMember(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys.contains("id") ?? false
    }

    /// Whether a request carries a progress token that is not a string or an integer,
    /// in `params` or in `params._meta`.
    private static func hasNonPlainProgressToken(_ params: Value?) -> Bool {
        guard case .object(let fields)? = params else { return false }
        var tokens = [fields["progressToken"]]
        if case .object(let meta)? = fields["_meta"] { tokens.append(meta["progressToken"]) }
        for case let token? in tokens {
            switch token {
            case .string, .int, .data: continue
            default: return true
            }
        }
        return false
    }

    /// The progress token a notification carries, as a string key.
    private static func progressToken(of data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let params = json["params"] as? [String: Any]
        else { return nil }
        // The token may sit directly in params (progress notifications) or in `_meta`.
        for container in [params, params["_meta"] as? [String: Any] ?? [:]] {
            if let string = container["progressToken"] as? String { return string }
            if let number = container["progressToken"] as? Int { return String(number) }
        }
        return nil
    }

    private static func subscriptionID(of data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let params = json["params"] as? [String: Any],
            let meta = params["_meta"] as? [String: Any]
        else { return nil }
        if let string = meta[MCP20.MetaKey.subscriptionID] as? String { return string }
        if let number = meta[MCP20.MetaKey.subscriptionID] as? Int { return String(number) }
        return nil
    }

    // MARK: - Termination

    private func terminate() async {
        guard !terminated else { return }
        terminated = true

        logger.debug("MCP \(Version.current) HTTP server transport terminated")

        for (id, continuation) in responseWaiters {
            continuation.resume(throwing: MCPError.connectionClosed)
            logger.debug("Cancelled waiter for request", metadata: ["requestID": "\(id)"])
        }
        responseWaiters.removeAll()
        for (_, stream) in openStreams { stream.continuation.finish() }
        openStreams.removeAll()
        progressRoutes.removeAll()
        httpRequestContexts.removeAll()

        incomingContinuation.finish()
    }
}

/// A transport that parks an exchange per request id, and so has to be told when the
/// server has finished a request without answering it.
///
/// Internal on purpose: `Server` is the only caller, and the only conformer is the
/// transport in this module. Nothing a consumer builds needs to name it.
protocol InFlightRequestAbandoning: Sendable {
    func abandon(_ id: ID) async
}

extension StatelessHTTPServerTransport: InFlightRequestAbandoning {}

/// Member values exactly as the client wrote them, found by key path.
///
/// `JSONSerialization` and `JSONDecoder` both turn `7.0`, `1e2` and `-0` into the
/// integers 7, 100 and 0, so after decoding nothing can tell them apart from the
/// integer literals. Only the written token can. The first member with a key wins, as
/// it does for both decoders. The body has already parsed as JSON, so this only has to
/// find tokens, not validate them.
struct WrittenJSON {
    private let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }

    /// The written value at `path`, e.g. `["params", "_meta", "progressToken"]`.
    func token(at path: [String]) -> String? {
        var start = skipWhitespace(from: 0)
        for (depth, key) in path.enumerated() {
            guard let value = member(key, inObjectAt: start) else { return nil }
            if depth == path.count - 1 { return String(decoding: bytes[value], as: UTF8.self) }
            start = value.lowerBound
        }
        return nil
    }

    /// Whether every token present at `paths` is plain. An absent token is fine.
    func tokensArePlain(at paths: [[String]]) -> Bool {
        paths.allSatisfy { path in token(at: path).map(Self.isPlain) ?? true }
    }

    /// Whether a written id or progress token is a JSON string or an integer literal:
    /// an optional `-`, digits with no leading zero, no fraction, no exponent, no `-0`,
    /// and a value that fits `Int`.
    static func isPlain(_ token: String) -> Bool {
        if token.hasPrefix("\"") { return true }
        let digits = token.hasPrefix("-") ? token.dropFirst() : Substring(token)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return false }
        if digits.hasPrefix("0") && (digits.count > 1 || token.hasPrefix("-")) { return false }
        return Int(token) != nil
    }

    private func member(_ key: String, inObjectAt start: Int) -> Range<Int>? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "{") else { return nil }
        var i = skipWhitespace(from: start + 1)
        while i < bytes.count, bytes[i] == UInt8(ascii: "\"") {
            let keyEnd = skipString(from: i)
            let name = try? JSONSerialization.jsonObject(
                with: Data(bytes[i..<keyEnd]), options: .fragmentsAllowed) as? String
            i = skipWhitespace(from: keyEnd)
            guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { return nil }
            let valueStart = skipWhitespace(from: i + 1)
            let valueEnd = skipValue(from: valueStart)
            if name == key { return valueStart..<valueEnd }
            i = skipWhitespace(from: valueEnd)
            guard i < bytes.count, bytes[i] == UInt8(ascii: ",") else { return nil }
            i = skipWhitespace(from: i + 1)
        }
        return nil
    }

    private func skipWhitespace(from start: Int) -> Int {
        var i = start
        while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        return i
    }

    private func skipString(from start: Int) -> Int {
        var i = start + 1
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "\\") { i += 2; continue }
            if bytes[i] == UInt8(ascii: "\"") { return i + 1 }
            i += 1
        }
        return i
    }

    private func skipValue(from start: Int) -> Int {
        guard start < bytes.count else { return start }
        switch bytes[start] {
        case UInt8(ascii: "\""):
            return skipString(from: start)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            // Matching brackets, ignoring any that sit inside strings.
            var depth = 0
            var i = start
            while i < bytes.count {
                switch bytes[i] {
                case UInt8(ascii: "\""): i = skipString(from: i); continue
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return i + 1 }
                default: break
                }
                i += 1
            }
            return i
        default:
            // A number or a literal runs to the next delimiter.
            var i = start
            while i < bytes.count, !",}] \t\n\r".utf8.contains(bytes[i]) { i += 1 }
            return i
        }
    }
}

/// A minimal read-only view of a JSON-RPC request body.
///
/// The transport needs the id, method and params before it has (or can have) a typed
/// decode, because the checks that come first — header mirroring, `_meta` validation,
/// removed-method refusal — all have to report the id they are refusing.
struct RequestEnvelope {
    let id: ID?
    let method: String?
    let params: Value?
    /// Present when the caller asked for progress notifications, which decides whether
    /// this request is answered with a JSON body or an SSE stream.
    let progressToken: String?

    init(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self.id = nil
            self.method = nil
            self.params = nil
            self.progressToken = nil
            return
        }
        // String-vs-number is preserved: `RequestId` is `string | integer` on the wire
        // and a client correlating on it will not match "7" against 7.
        if let string = json["id"] as? String {
            self.id = .string(string)
        } else if let number = json["id"] as? Int {
            self.id = .number(number)
        } else {
            self.id = nil
        }
        self.method = json["method"] as? String
        let rawParams = json["params"] as? [String: Any]
        if let params = json["params"],
            let encoded = try? JSONSerialization.data(withJSONObject: params),
            let value = try? JSONDecoder().decode(Value.self, from: encoded)
        {
            self.params = value
        } else {
            self.params = nil
        }
        var token: String?
        for container in [rawParams ?? [:], rawParams?["_meta"] as? [String: Any] ?? [:]] {
            if let string = container["progressToken"] as? String { token = string; break }
            if let number = container["progressToken"] as? Int { token = String(number); break }
        }
        self.progressToken = token
    }
}
