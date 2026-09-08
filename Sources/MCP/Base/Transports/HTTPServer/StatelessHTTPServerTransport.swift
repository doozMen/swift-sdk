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

    /// Request id → an open SSE response stream.
    ///
    /// Two kinds of request get one: a `subscriptions/listen` (which never ends until
    /// the server tears it down) and any request that asked for progress (which ends
    /// with its own final response). Both are keyed the same way because both deliver
    /// their response — if they have one — on the stream rather than as a JSON body.
    private var openStreams: [String: AsyncThrowingStream<Data, Swift.Error>.Continuation] = [:]

    /// Progress token → the request id whose stream its notifications belong on.
    ///
    /// The token is chosen by the client and is opaque; the server just has to send
    /// notifications carrying it back to the exchange that asked. Without this map a
    /// progress notification has no addressable destination in a POST-only protocol
    /// and is silently dropped — which is what made `tools-call-with-progress` fail.
    private var progressRoutes: [String: String] = [:]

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
            // A `subscriptions/listen` result means the server tore the stream down
            // gracefully: deliver it on the stream, then close it.
            if let stream = openStreams.removeValue(forKey: id) {
                progressRoutes = progressRoutes.filter { $0.value != id }
                stream.yield(sseFrame(data))
                stream.finish()
                return
            }
            guard let continuation = responseWaiters.removeValue(forKey: id) else {
                logger.debug(
                    "No waiter for response, may have timed out",
                    metadata: ["requestID": "\(id)"]
                )
                return
            }
            continuation.resume(returning: data)

        case .notification(let method):
            // Two ways a notification is addressed in a POST-only protocol: it names a
            // subscription stream, or it carries the progress token of a request whose
            // stream is still open. Anything else has nowhere to go.
            let target =
                Self.subscriptionID(of: data)
                ?? Self.progressToken(of: data).flatMap { progressRoutes[$0] }
            guard let target else {
                logger.debug(
                    "Untargeted notification dropped: this revision has no standalone stream",
                    metadata: ["method": "\(method)"]
                )
                return
            }
            guard let stream = openStreams[target] else {
                logger.debug(
                    "Notification for a closed subscription dropped",
                    metadata: ["method": "\(method)", "subscriptionID": "\(target)"]
                )
                return
            }
            stream.yield(sseFrame(data))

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
        case .notification, .response:
            // Yield to the server and acknowledge. A notification has no id, so there
            // is nothing to correlate and nothing to wait for.
            incomingContinuation.yield(body)
            return .accepted()

        case .request(let id, let method):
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
        if responseWaiters[requestID] != nil || httpRequestContexts[requestID] != nil {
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

        httpRequestContexts[requestID] = request
        incomingContinuation.yield(body)

        let responseData: Data
        do {
            responseData = try await withCheckedThrowingContinuation { continuation in
                responseWaiters[requestID] = continuation
            }
        } catch {
            httpRequestContexts.removeValue(forKey: requestID)
            responseWaiters.removeValue(forKey: requestID)
            return .error(
                statusCode: 500,
                .internalError("Error processing request: \(error.localizedDescription)"),
                id: typedID
            )
        }

        httpRequestContexts.removeValue(forKey: requestID)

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
        if openStreams[requestID] != nil {
            return .error(
                statusCode: 409,
                .invalidRequest("Conflict: subscription \(requestID) is already open"),
                id: RequestEnvelope(body).id
            )
        }

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        openStreams[requestID] = continuation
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
    private func openProgressStream(
        _ body: Data,
        requestID: String,
        token: String,
        typedID: ID?,
        request: HTTPRequest
    ) async -> HTTPResponse {
        if openStreams[requestID] != nil || responseWaiters[requestID] != nil
            || httpRequestContexts[requestID] != nil
        {
            return .error(
                statusCode: 409,
                .invalidRequest(
                    "Conflict: request id \(requestID) is already in flight; "
                        + "JSON-RPC request ids must be unique among a client's concurrent requests"),
                id: typedID
            )
        }

        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        openStreams[requestID] = continuation
        progressRoutes[token] = requestID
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
        openStreams.removeValue(forKey: requestID)?.finish()
        progressRoutes = progressRoutes.filter { $0.value != requestID }
        httpRequestContexts.removeValue(forKey: requestID)
    }

    /// Abandon an in-flight request because its client disconnected.
    public func cancelInFlight(requestID: String) {
        responseWaiters.removeValue(forKey: requestID)?
            .resume(throwing: CancellationError())
        httpRequestContexts.removeValue(forKey: requestID)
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
        for (_, stream) in openStreams { stream.finish() }
        openStreams.removeAll()
        progressRoutes.removeAll()
        httpRequestContexts.removeAll()

        incomingContinuation.finish()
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
