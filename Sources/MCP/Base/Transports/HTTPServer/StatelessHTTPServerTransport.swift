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

    // MARK: - Per-exchange state, keyed by the id this transport minted

    /// What one client sent: the values the transport replaced on the way in and must
    /// put back on every message that leaves for that client.
    ///
    /// JSON-RPC ids are chosen by the client, and this transport serves many clients at
    /// once with no session left to scope them: every Claude Code session counts from 0
    /// and sends `progressToken = id`, so two sessions in flight at once carry the same
    /// ids. Keying any state on a client's id therefore had to refuse the second caller
    /// (409) or let it displace the first — a hung exchange, or one handler reading
    /// another caller's `Authorization` header (upstream #254, #267).
    ///
    /// So a client's id never reaches the Server. The transport mints its own, unique for
    /// the life of the process and never reused, splices it over the client's id and
    /// progress token (``JSONRPCSpans``), and restores the client's values on the way out.
    private struct Exchange {
        let clientID: ID
        let clientToken: ID?
    }

    /// Minted id → what the client sent.
    private var exchanges: [String: Exchange] = [:]

    /// Random per transport, so a minted id is not something a client can predict. It
    /// would not help to: only the Server ever sees minted ids, and a client's id is
    /// never looked up as one.
    private let mintPrefix = "exchange-\(UUID().uuidString.lowercased())-"
    private var mintCount = 0

    /// Minted id → the continuation the HTTP handler is parked on.
    private var responseWaiters: [String: CheckedContinuation<Data, any Error>] = [:]

    /// Minted id → the originating HTTP request, surfaced to handlers via
    /// ``Server/currentHandlerContext``.
    private var httpRequestContexts: [String: HTTPRequest] = [:]

    /// An open SSE response stream, and what it was opened for.
    ///
    /// Two kinds of request get one: a `subscriptions/listen` (which never ends until
    /// the server tears it down) and any request that asked for progress (which ends
    /// with its own final response). Both deliver their response — if they have one —
    /// on the stream rather than as a JSON body.
    ///
    /// The kind decides what may be delivered on it: a subscription-tagged notification
    /// only on a listen stream, a progress notification only on a progress stream.
    private struct OpenStream {
        enum Kind { case listen, progress }
        let kind: Kind
        let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    }

    /// Minted id → its open SSE response stream.
    private var openStreams: [String: OpenStream] = [:]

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

    /// Routes an outgoing server message to whoever is waiting for it, with the client's
    /// own ids put back.
    ///
    /// - A response goes to the parked HTTP exchange with the matching (minted) id.
    /// - A notification tagged with `_meta["io.modelcontextprotocol/subscriptionId"]`
    ///   goes to that `subscriptions/listen` stream; one carrying a progress token goes
    ///   to the stream of the request that asked for progress.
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
        case .response(let minted):
            // The answer ends its exchange, whichever shape the exchange took: the final
            // frame of a progress stream, the graceful teardown of a listen stream, or a
            // parked JSON body. The exchange is retired HERE, by the code that ends it —
            // never by the parked handler after its await returns.
            let delivered = restoringClientValues(in: data, for: minted)
            if let stream = openStreams[minted] {
                stream.continuation.yield(sseFrame(delivered))
            } else if let continuation = responseWaiters.removeValue(forKey: minted) {
                continuation.resume(returning: delivered)
            } else {
                logger.debug(
                    "No waiter for response: its client went away, or it was cancelled",
                    metadata: ["requestID": "\(minted)"]
                )
                return
            }
            retire(minted)

        case .notification(let method):
            guard let (minted, kind) = Self.destination(of: data) else {
                logger.debug(
                    "Untargeted notification dropped: this revision has no standalone stream",
                    metadata: ["method": "\(method)"]
                )
                return
            }
            guard let stream = openStreams[minted], stream.kind == kind else {
                logger.debug(
                    "Notification for a closed stream dropped",
                    metadata: ["method": "\(method)", "requestID": "\(minted)"]
                )
                return
            }
            stream.continuation.yield(sseFrame(restoringClientValues(in: data, for: minted)))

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

        // Scanned after validation, so every refusal above still echoes the client's id.
        // Every rewrite below is a splice into these spans, and the duplicate-key check
        // has to pass before anything trusts a member.
        let spans: JSONRPCSpans
        do {
            spans = try JSONRPCSpans(body)
        } catch {
            return .error(statusCode: 400, .invalidRequest("\(error)"), id: envelope.id)
        }

        switch messageKind {
        case .notification(let method):
            // The classifier calls a message with an unreadable id (`7.5`, `null`, an
            // object) a notification. It is a malformed request: answering 202 would
            // leave its sender waiting for a response that never comes.
            if spans.id != nil {
                return .error(
                    statusCode: 400,
                    .invalidRequest("a request id must be a string or an integer"))
            }
            if method == CancelledNotification.name {
                forwardClientCancellation(body, spans: spans)
                return .accepted()
            }
            incomingContinuation.yield(body)
            return .accepted()

        case .response:
            incomingContinuation.yield(body)
            return .accepted()

        case .request(_, let method):
            return await admit(body, spans: spans, method: method, request: request)
        }
    }

    /// Mints an id for one request, splices it over the client's id and progress token,
    /// and opens the exchange the Server's answer will come back to.
    private func admit(
        _ body: Data, spans: JSONRPCSpans, method: String, request: HTTPRequest
    ) async -> HTTPResponse {
        let idRange: Range<Int>
        let tokenRange: Range<Int>?
        let clientID: ID
        let clientToken: ID?
        do {
            guard let range = spans.id else { throw JSONRPCSpans.Malformed("a request needs an id") }
            idRange = range
            clientID = try spans.wireID(at: range)
            tokenRange = try spans.requestProgressToken()
            clientToken = try tokenRange.map { try spans.wireID(at: $0) }
        } catch {
            return .error(statusCode: 400, .invalidRequest("\(error)"))
        }

        // One minted value serves as both id and token: the token only has to find its
        // way back to this exchange.
        let minted = mint()
        let quoted = Data("\"\(minted)\"".utf8)
        let rewritten = spans.splicing([(idRange, quoted)] + (tokenRange.map { [($0, quoted)] } ?? []))

        // Park only what the Server will answer, under the id it will answer to. A body
        // the Server cannot decode as a request is handled as something else and never
        // answered, so parking it would hang the exchange.
        guard let decoded = try? JSONDecoder().decode(AnyRequest.self, from: rewritten),
            decoded.id == .string(minted)
        else {
            return .error(statusCode: 400, .invalidRequest(nil), id: clientID)
        }

        // A minted id is never reused, so this only fires on a minting bug — and then it
        // must refuse rather than displace: displacing is the bug this design removes.
        if isInFlight(minted) {
            logger.error("Minted request id collided", metadata: ["requestID": "\(minted)"])
            return .error(statusCode: 500, .internalError("Request id collision"), id: clientID)
        }
        exchanges[minted] = Exchange(clientID: clientID, clientToken: clientToken)

        if method == SubscriptionsListen.name {
            return openStream(.listen, rewritten, minted: minted, request: request)
        }
        // A request that asked for progress gets an SSE response: the notifications
        // have to reach the caller BEFORE the final response, and a single JSON body
        // cannot carry anything that arrives first.
        if clientToken != nil {
            return openStream(.progress, rewritten, minted: minted, request: request)
        }
        return await handleJSONRPCRequest(rewritten, minted: minted, clientID: clientID, request: request)
    }

    private func handleJSONRPCRequest(
        _ body: Data,
        minted: String,
        clientID: ID,
        request: HTTPRequest
    ) async -> HTTPResponse {
        httpRequestContexts[minted] = request
        incomingContinuation.yield(body)

        // Whoever resumes this continuation has already retired the exchange (see
        // `retire`), so nothing is cleaned up after the await.
        //
        // The cancellation handler is the spec's disconnect rule: "a server MUST treat a
        // client disconnect as cancellation of that request". An adapter that cancels the
        // task serving an HTTP exchange when its connection closes gets exactly that,
        // with no request id to look up — the task IS the exchange.
        let responseData: Data
        do {
            responseData = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    responseWaiters[minted] = continuation
                }
            } onCancel: { [weak self] in
                Task { await self?.clientWentAway(minted) }
            }
        } catch is CancellationError {
            // The server will never answer: its handler was cancelled, or the client
            // went away. The exchange still has to end with something correlatable.
            return Self.cancelledResponse(id: clientID)
        } catch {
            return .error(
                statusCode: 500,
                .internalError("Error processing request: \(error.localizedDescription)"),
                id: clientID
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

    /// Opens the SSE response for a `subscriptions/listen` request or for a request
    /// that asked for progress.
    ///
    /// The stream is handed back immediately, before the handler has run: for a listen,
    /// the acknowledgement the server sends is itself the first frame, and it cannot be
    /// delivered to a stream that does not exist yet.
    private func openStream(
        _ kind: OpenStream.Kind, _ body: Data, minted: String, request: HTTPRequest
    ) -> HTTPResponse {
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        // A stream its client stops reading — the connection closed and the adapter
        // cancelled the task iterating it — is the disconnect rule again. `.finished` is
        // this transport ending the stream itself, which every completed exchange does,
        // and is not a cancellation.
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.clientWentAway(minted) }
        }
        openStreams[minted] = OpenStream(kind: kind, continuation: continuation)
        httpRequestContexts[minted] = request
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

    // MARK: - Cancellation

    /// Close an open subscription stream because its HTTP channel went away.
    ///
    /// `requestID` is a minted id, or the client's id when exactly one exchange in
    /// flight carries it. An adapter that cancels the task serving the exchange needs
    /// neither: see ``handleRequest(_:)``.
    public func closeListenStream(requestID: String) {
        exchange(named: requestID).map(clientWentAway)
    }

    /// Abandon an in-flight request because its client disconnected.
    ///
    /// `requestID` is resolved as in ``closeListenStream(requestID:)``.
    public func cancelInFlight(requestID: String) {
        exchange(named: requestID).map(clientWentAway)
    }

    /// The server has finished `id` without answering it: its handler threw
    /// `CancellationError`.
    ///
    /// Called only once the handler task has ended, never when a cancellation arrives,
    /// so the exchange stays open for a handler that ignores cancellation and answers.
    func abandon(_ id: ID) {
        retire(id.description)
    }

    /// The client behind `minted` is gone: cancel the Server's handler, end the exchange.
    ///
    /// Retired at once, unlike a client's own cancellation: nothing waits for the answer
    /// any more, and a minted id is never reused, so a handler that answers late finds
    /// no exchange and its answer is dropped — it cannot reach another request.
    private func clientWentAway(_ minted: String) {
        guard exchanges[minted] != nil else { return }
        forwardCancellation(of: minted, reason: "client disconnected")
        retire(minted)
    }

    /// A client's `notifications/cancelled` names the client's id, which the Server
    /// never saw. Forward it under the minted id when it names exactly one exchange.
    private func forwardClientCancellation(_ body: Data, spans: JSONRPCSpans) {
        guard let range = try? spans.cancelledRequestID(),
            let clientID = try? spans.wireID(at: range)
        else {
            logger.debug("Cancellation without a usable requestId ignored")
            return
        }
        guard let minted = exchangeToCancel(clientID) else {
            logger.debug(
                "Cancellation ignored: it does not name exactly one request in flight",
                metadata: ["requestID": "\(clientID)"])
            return
        }
        let params = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["params"]
        let reason = (params as? [String: Any])?["reason"] as? String
        forwardCancellation(of: minted, reason: reason)
    }

    /// Which exchange a client's cancellation names, or `nil` to ignore it.
    ///
    /// There is no session to say which caller sent it, so a client id may name several
    /// exchanges at once — two Claude Code sessions both have an id 3 in flight. The
    /// spec lets a server ignore a cancellation for a request it does not know.
    private func exchangeToCancel(_ clientID: ID) -> String? {
        let matches = exchanges.filter { $0.value.clientID == clientID }.map(\.key)
        return matches.count == 1 ? matches[0] : nil
    }

    /// The exchange an adapter names: a minted id, or a client's id carried by exactly
    /// one exchange in flight.
    private func exchange(named requestID: String) -> String? {
        if exchanges[requestID] != nil { return requestID }
        let matches = exchanges.filter { $0.value.clientID.description == requestID }.map(\.key)
        return matches.count == 1 ? matches[0] : nil
    }

    /// Hands the Server a cancellation for a minted id.
    private func forwardCancellation(of minted: String, reason: String?) {
        var params: [String: Any] = ["requestId": minted]
        if let reason { params["reason"] = reason }
        let message: [String: Any] = [
            "jsonrpc": "2.0", "method": CancelledNotification.name, "params": params,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        incomingContinuation.yield(data)
    }

    // MARK: - In-flight bookkeeping

    private func mint() -> String {
        mintCount += 1
        return mintPrefix + String(mintCount)
    }

    /// Whether any exchange still holds `minted`.
    private func isInFlight(_ minted: String) -> Bool {
        exchanges[minted] != nil || responseWaiters[minted] != nil
            || openStreams[minted] != nil || httpRequestContexts[minted] != nil
    }

    /// Release everything held under `minted`, ending its exchange if it is still open.
    ///
    /// The ONE exit every path goes through: a delivered response, a handler the
    /// server cancelled (``abandon(_:)``), a client that went away.
    private func retire(_ minted: String) {
        openStreams.removeValue(forKey: minted)?.continuation.finish()
        responseWaiters.removeValue(forKey: minted)?.resume(throwing: CancellationError())
        httpRequestContexts.removeValue(forKey: minted)
        exchanges.removeValue(forKey: minted)
    }

    // MARK: - Restoring the client's values

    /// `data` with the client's own values back wherever the Server wrote the minted id:
    /// the response id, a progress notification's token, and the subscription id of a
    /// listen acknowledgement, of a notification on a listen stream and of the listen
    /// result (which the schema says "equals this response's id").
    ///
    /// The value is encoded exactly as the Server encodes, so the bytes a client
    /// receives are the bytes it received before ids were minted.
    private func restoringClientValues(in data: Data, for minted: String) -> Data {
        guard let exchange = exchanges[minted] else { return data }
        do {
            let spans = try JSONRPCSpans(data)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var edits: [(Range<Int>, Data)] = []
            func restore(_ range: Range<Int>?, to value: ID?) throws {
                guard let range, let value, (try? spans.wireID(at: range)) == .string(minted)
                else { return }
                edits.append((range, try encoder.encode(value)))
            }
            try restore(spans.id, to: exchange.clientID)
            try restore(spans.notificationProgressToken(), to: exchange.clientToken)
            try restore(spans.notificationSubscriptionID(), to: exchange.clientID)
            try restore(spans.resultSubscriptionID(), to: exchange.clientID)
            return spans.splicing(edits)
        } catch {
            logger.error(
                "Could not restore a client's id in an outgoing message",
                metadata: ["error": "\(error)"])
            return data
        }
    }

    /// The stream an outgoing notification belongs on: the listen stream its
    /// subscription id names, or the progress stream its token names.
    private static func destination(of data: Data) -> (String, OpenStream.Kind)? {
        guard let spans = try? JSONRPCSpans(data) else { return nil }
        if let range = try? spans.notificationSubscriptionID(),
            case .string(let minted)? = try? spans.wireID(at: range)
        {
            return (minted, .listen)
        }
        if let range = try? spans.notificationProgressToken(),
            case .string(let minted)? = try? spans.wireID(at: range)
        {
            return (minted, .progress)
        }
        return nil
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
        httpRequestContexts.removeAll()
        exchanges.removeAll()

        incomingContinuation.finish()
    }
}

/// A transport that parks an exchange per request, and so has to be told when the
/// server has finished a request without answering it.
///
/// Internal on purpose: `Server` is the only caller, and the only conformer is the
/// transport in this module. Nothing a consumer builds needs to name it.
protocol InFlightRequestAbandoning: Sendable {
    func abandon(_ id: ID) async
}

extension StatelessHTTPServerTransport: InFlightRequestAbandoning {}

/// A minimal read-only view of a JSON-RPC request body.
///
/// The transport needs the id, method and params before it has (or can have) a typed
/// decode, because the checks that come first — header mirroring, `_meta` validation,
/// removed-method refusal — all have to report the id they are refusing.
struct RequestEnvelope {
    let id: ID?
    let method: String?
    let params: Value?

    init(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self.id = nil
            self.method = nil
            self.params = nil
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
        if let params = json["params"],
            let encoded = try? JSONSerialization.data(withJSONObject: params),
            let value = try? JSONDecoder().decode(Value.self, from: encoded)
        {
            self.params = value
        } else {
            self.params = nil
        }
    }
}
