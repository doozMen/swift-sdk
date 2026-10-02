import Logging

import struct Foundation.Data
import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// Model Context Protocol server
public actor Server {
    /// The server configuration
    public struct Configuration: Hashable, Codable, Sendable {
        /// The default configuration.
        public static let `default` = Configuration(strict: false)

        /// Retained as a spelling of ``default``.
        ///
        /// In MCP 2026-07-28 there is no handshake to be strict about: every request
        /// carries its own protocol version and capability declaration, and the
        /// obligations that used to be gated on `strict` — version pinning, `_meta`
        /// validation, capability agreement — are now unconditional MUSTs. So this
        /// flag no longer changes behaviour. It is kept, and kept `public`, only so
        /// that the ~21 consumers passing `.strict` or `Configuration(strict:)`
        /// continue to compile; a fleet-wide trim is separate work.
        public static let strict = Configuration(strict: true)

        /// No longer consulted. See ``strict``.
        @available(*, deprecated, message: "MCP 2026-07-28 has no handshake to gate; this flag is ignored.")
        public var strict: Bool
    }

    /// Implementation information
    public struct Info: Hashable, Codable, Sendable {
        /// The server name
        public let name: String
        /// A human-readable server title for display
        public let title: String?
        /// The server version
        public let version: String
        /// Optional description of the server
        public let description: String?
        /// Optional website URL for the server
        public let websiteUrl: String?
        /// Optional set of sized icons for display in a user interface
        public let icons: [Icon]?

        public init(
            name: String,
            version: String,
            title: String? = nil,
            description: String? = nil,
            websiteUrl: String? = nil,
            icons: [Icon]? = nil
        ) {
            self.name = name
            self.title = title
            self.version = version
            self.description = description
            self.websiteUrl = websiteUrl
            self.icons = icons
        }
    }

    /// Server capabilities
    public struct Capabilities: Hashable, Codable, Sendable {
        /// Resources capabilities
        public struct Resources: Hashable, Codable, Sendable {
            /// Whether the resource can be subscribed to
            public var subscribe: Bool?
            /// Whether the list of resources has changed
            public var listChanged: Bool?

            public init(
                subscribe: Bool? = nil,
                listChanged: Bool? = nil
            ) {
                self.subscribe = subscribe
                self.listChanged = listChanged
            }
        }

        /// Tools capabilities
        public struct Tools: Hashable, Codable, Sendable {
            /// Whether the server notifies clients when tools change
            public var listChanged: Bool?

            public init(listChanged: Bool? = nil) {
                self.listChanged = listChanged
            }
        }

        /// Prompts capabilities
        public struct Prompts: Hashable, Codable, Sendable {
            /// Whether the server notifies clients when prompts change
            public var listChanged: Bool?

            public init(listChanged: Bool? = nil) {
                self.listChanged = listChanged
            }
        }

        /// Logging capabilities
        public struct Logging: Hashable, Codable, Sendable {
            public init() {}
        }

        /// Completions capabilities
        public struct Completions: Hashable, Codable, Sendable {
            public init() {}
        }

        /// Completions capabilities
        public var completions: Completions?
        /// Logging capabilities
        public var logging: Logging?
        /// Prompts capabilities
        public var prompts: Prompts?
        /// Resources capabilities
        public var resources: Resources?
        /// Tools capabilities
        public var tools: Tools?
        /// Experimental capabilities
        public var experimental: [String: [String: Value]]?

        public init(
            completions: Completions? = nil,
            logging: Logging? = nil,
            prompts: Prompts? = nil,
            resources: Resources? = nil,
            tools: Tools? = nil,
            experimental: [String: [String: Value]]? = nil
        ) {
            self.completions = completions
            self.logging = logging
            self.prompts = prompts
            self.resources = resources
            self.tools = tools
            self.experimental = experimental
        }
    }

    /// Server information
    private let serverInfo: Server.Info
    /// The server connection
    private var connection: (any Transport)?
    /// The server logger
    private var logger: Logger? {
        get async {
            await connection?.logger
        }
    }

    /// The server name
    public nonisolated var name: String { serverInfo.name }
    /// A human-readable server title
    public nonisolated var title: String? { serverInfo.title }
    /// The server version
    public nonisolated var version: String { serverInfo.version }
    /// Instructions describing how to use the server and its features
    ///
    /// This can be used by clients to improve the LLM's understanding of
    /// available tools, resources, etc.
    /// It can be thought of like a "hint" to the model.
    /// For example, this information MAY be added to the system prompt.
    public nonisolated let instructions: String?
    /// The server capabilities
    public var capabilities: Capabilities
    /// The server configuration
    public var configuration: Configuration

    /// Request handlers
    private var methodHandlers: [String: RequestHandlerBox] = [:]
    /// Notification handlers
    private var notificationHandlers: [String: [NotificationHandlerBox]] = [:]
    /// Pending request tasks (for cancellation support)
    private var pendingRequestTasks: [ID: Task<Response<AnyMethod>, Error>] = [:]

    /// Pending requests sent to the client, awaiting responses
    private var pendingRequests: [ID: AnyPendingRequest] = [:]

    /// Live `subscriptions/listen` streams: the filter each one opted into, by the
    /// JSON-RPC id of the request that opened it.
    ///
    /// This replaces both the old `subscriptions` map and the standalone GET stream.
    /// There is deliberately no client-identity state next to it — MCP 2026-07-28
    /// removed the handshake, and the spec is explicit that a server "MUST NOT infer
    /// capabilities from prior requests", so anything remembered about a client
    /// between requests would be a protocol violation waiting to happen.
    private var listenStreams: [ID: SubscriptionsListen.Filter] = [:]
    /// The task for the message handling loop
    private var task: Task<Void, Never>?

    public init(
        name: String,
        version: String,
        title: String? = nil,
        instructions: String? = nil,
        capabilities: Server.Capabilities = .init(),
        configuration: Configuration = .default
    ) {
        self.serverInfo = Server.Info(name: name, version: version, title: title)
        self.capabilities = capabilities
        self.configuration = configuration
        self.instructions = instructions
    }

    /// Start the server.
    ///
    /// - Parameter transport: The transport to serve on.
    ///
    /// There is no `initializeHook` parameter any more: MCP 2026-07-28 has no
    /// `initialize` request to hook. Per-request client information is available to
    /// each handler through ``Server/currentHandlerContext``'s ``HandlerContext/requestMeta``.
    public func start(transport: any Transport) async throws {
        self.connection = transport
        registerDefaultHandlers()
        registerCancellationHandler()
        try await transport.connect()

        await logger?.debug(
            "Server started", metadata: ["name": "\(name)", "version": "\(version)"]
        )

        // Start message handling loop
        task = Task {
            do {
                let stream = await transport.receive()
                for try await data in stream {
                    if Task.isCancelled { break }  // Check cancellation inside loop

                    var requestID: ID?
                    do {
                        // Attempt to decode as batch first, then as individual response, request, or notification
                        let decoder = JSONDecoder()
                        if let batch = try? decoder.decode(Server.Batch.self, from: data) {
                            try await handleBatch(batch)
                        } else if let response = try? decoder.decode(AnyResponse.self, from: data) {
                            await handleResponse(response)
                        } else if let request = try? decoder.decode(AnyRequest.self, from: data) {
                            // Handle request in a separate task to avoid blocking the receive loop
                            Task {
                                _ = try? await self.handleRequest(request, sendResponse: true)
                            }
                        } else if let message = try? decoder.decode(AnyMessage.self, from: data) {
                            try await handleMessage(message)
                        } else {
                            // Try to extract request ID from raw JSON if possible
                            if let json = try? JSONDecoder().decode(
                                [String: Value].self, from: data),
                                let idValue = json["id"]
                            {
                                if let strValue = idValue.stringValue {
                                    requestID = .string(strValue)
                                } else if let intValue = idValue.intValue {
                                    requestID = .number(intValue)
                                }
                            }
                            throw MCPError.parseError("Invalid message format")
                        }
                    } catch let error where MCPError.isResourceTemporarilyUnavailable(error) {
                        // Resource temporarily unavailable, retry after a short delay
                        try? await Task.sleep(for: .milliseconds(10))
                        continue
                    } catch {
                        await logger?.error(
                            "Error processing message", metadata: ["error": "\(error)"])
                        let response = AnyMethod.response(
                            id: requestID ?? .random,
                            error: error as? MCPError
                                ?? MCPError.internalError(error.localizedDescription)
                        )
                        try? await send(response)
                    }
                }
            } catch {
                await logger?.error(
                    "Fatal error in message handling loop", metadata: ["error": "\(error)"])
            }
            await logger?.debug("Server finished", metadata: [:])
        }
    }

    /// Stop the server
    public func stop() async {
        task?.cancel()
        task = nil

        // Clear pending requests with errors
        let pendingRequestsToCancel = self.pendingRequests
        self.pendingRequests = [:]
        for (_, request) in pendingRequestsToCancel {
            request.resume(throwing: MCPError.internalError("Server disconnected"))
        }

        if let connection = connection {
            await connection.disconnect()
        }
        connection = nil
    }

    public func waitUntilCompleted() async {
        await task?.value
    }

    // MARK: - Request Context

    /// Per-dispatch context the SDK attaches to the currently executing handler.
    ///
    /// Exposed via the ``Server/currentHandlerContext`` task-local so method
    /// handlers can observe the originating HTTP request (headers, auth, path,
    /// body) without changing the `withMethodHandler` signature.
    public struct HandlerContext: Sendable {
        /// The JSON-RPC request id of the in-flight request. SDK-internal use
        /// (e.g. transports closing an SSE stream mid-call per SEP-1699).
        package let id: ID

        /// The originating HTTP request, if the active transport conforms to
        /// ``HTTPContextProviding``. `nil` for transports that don't carry HTTP
        /// context (stdio, in-memory) or for handlers reached off the dispatch
        /// path.
        public let httpContext: HTTPRequest?

        /// What this request declared about its client: protocol version,
        /// capabilities, optional identity, and the log level it opted into.
        ///
        /// This is where the information the `initialize` handshake used to carry now
        /// lives. It is per-request by design — the same client may declare different
        /// capabilities on its next call, and a server must honour what THIS request
        /// said.
        public let requestMeta: RequestMeta?

        /// Write a ``CacheHint`` here to control the `ttlMs`/`cacheScope` stamped onto
        /// the result of a cacheable method. Left untouched, the result is marked
        /// immediately stale and private.
        public let cache: CacheHintBox

        /// The answers a client sent back on an MRTR retry, if this request is one.
        ///
        /// `nil` on a first attempt. Handlers rarely read this directly — the
        /// round-trip helpers (`requestSampling`, `requestElicitation`, `listRoots`)
        /// consult it and either return the answer or throw the ask.
        public let inputResponses: InputResponses?

        package init(
            id: ID,
            httpContext: HTTPRequest?,
            requestMeta: RequestMeta? = nil,
            cache: CacheHintBox = CacheHintBox(),
            inputResponses: InputResponses? = nil
        ) {
            self.id = id
            self.httpContext = httpContext
            self.requestMeta = requestMeta
            self.cache = cache
            self.inputResponses = inputResponses
        }
    }

    /// The handler context for the currently executing method handler.
    ///
    /// Set via `@TaskLocal` before dispatching each request, so it propagates
    /// automatically into the handler task. `nil` outside of a handler.
    ///
    /// When spawning `Task.detached { … }` from inside a handler, capture the
    /// value up front — detached tasks do not inherit task-locals:
    ///
    /// ```swift
    /// let ctx = Server.currentHandlerContext
    /// Task.detached { await doWork(with: ctx?.httpContext) }
    /// ```
    @TaskLocal public static var currentHandlerContext: HandlerContext? = nil

    // MARK: - Registration

    /// Register a method handler
    @discardableResult
    public func withMethodHandler<M: Method>(
        _ type: M.Type,
        handler: @escaping @Sendable (M.Parameters) async throws -> M.Result
    ) -> Self {
        methodHandlers[M.name] = TypedRequestHandler { (request: Request<M>) -> Response<M> in
            let result = try await handler(request.params)
            return Response(id: request.id, result: result)
        }
        return self
    }

    /// Register a notification handler
    @discardableResult
    public func onNotification<N: Notification>(
        _ type: N.Type,
        handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) -> Self {
        let handlers = notificationHandlers[N.name, default: []]
        notificationHandlers[N.name] = handlers + [TypedNotificationHandler(handler)]
        return self
    }

    // MARK: - Sending

    // MARK: - Multi-round trips (SEP-2322)

    /// Either return the client's answer, or ask for it.
    ///
    /// This is the whole of MRTR from a handler's point of view. On the first attempt
    /// there is no answer in the request, so the ask is thrown and the dispatcher turns
    /// it into an `input_required` result. The client fulfils it and retries the
    /// ORIGINAL request with `inputResponses[key]` filled in; on that pass the answer is
    /// decoded and returned, and the handler continues as if it had simply been called.
    ///
    /// So a handler reads the same either way:
    ///
    /// ```swift
    /// let roots = try await server.listRoots()   // asks, or answers
    /// ```
    ///
    /// - Parameter key: the correlation key. Distinct keys let one handler have several
    ///   asks outstanding at once; the default is fine when it has one.
    func roundTrip<M: Method>(key: String, request: Request<M>) async throws -> M.Result {
        // MRTR only has meaning INSIDE a handler: the ask travels back as that
        // request's own result, so with no request in flight there is nowhere to put
        // it. Saying so plainly matters — the alternative was a bare `-32021 requires
        // the client sampling capability`, which blames the caller's capabilities for
        // what is actually a call from the wrong place.
        guard let context = Server.currentHandlerContext else {
            throw MCPError.internalError(
                """
                \(M.name) can only be requested from inside a method handler. MCP \
                \(Version.current) removed server-initiated requests: the ask is \
                returned as the in-flight request's own `input_required` result \
                (SEP-2322), so there must be a request to attach it to.
                """)
        }
        if let responses = context.inputResponses, let answer = responses.inputResponses[key] {
            let data = try JSONEncoder().encode(answer)
            return try JSONDecoder().decode(M.Result.self, from: data)
        }
        throw try InputRequiredSignal(
            result: .asking(
                key: key,
                request: request,
                requestState: Server.currentHandlerContext?.inputResponses?.requestState))
    }

    /// Send a response to a request
    public func send<M: Method>(_ response: Response<M>) async throws {
        guard let connection = connection else {
            throw MCPError.internalError("Server connection not initialized")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let responseData = try encoder.encode(response)
        try await connection.send(responseData)
    }

    /// Send a notification to connected clients
    public func notify<N: Notification>(_ notification: Message<N>) async throws {
        guard let connection = connection else {
            throw MCPError.internalError("Server connection not initialized")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let notificationData = try encoder.encode(notification)
        try await connection.send(notificationData)
    }

    /// Send a request to the client and return a Task for the response
    private func send<M: Method>(_ request: Request<M>) throws -> Task<M.Result, Error> {
        guard let connection = connection else {
            throw MCPError.internalError("Server connection not initialized")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let requestData = try encoder.encode(request)

        let requestTask = Task<M.Result, Error> {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    // Add pending response before sending
                    self.addPendingResponse(
                        id: request.id,
                        continuation: continuation,
                        type: M.Result.self
                    )

                    // Send the request
                    do {
                        try await connection.send(requestData)
                    } catch {
                        // If send fails, remove pending response and resume with error
                        if self.removePendingResponse(id: request.id) != nil {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        }

        return requestTask
    }

    /// Send a request and await its response
    private func sendAndAwait<M: Method>(_ request: Request<M>) async throws -> M.Result {
        let task = try send(request)
        return try await task.value
    }

    private func addPendingResponse<T: Sendable & Decodable>(
        id: ID,
        continuation: CheckedContinuation<T, Swift.Error>,
        type: T.Type
    ) {
        pendingRequests[id] = AnyPendingRequest(
            PendingRequest(continuation: continuation)
        )
    }

    private func removePendingResponse(id: ID) -> AnyPendingRequest? {
        return pendingRequests.removeValue(forKey: id)
    }

    // MARK: - Sampling

    /// Request sampling from the connected client
    ///
    /// Sampling allows servers to request LLM completions through the client,
    /// enabling sophisticated agentic behaviors while maintaining human-in-the-loop control.
    ///
    /// The sampling flow follows these steps:
    /// 1. Server sends a `sampling/createMessage` request to the client
    /// 2. Client reviews the request and can modify it
    /// 3. Client samples from an LLM
    /// 4. Client reviews the completion
    /// 5. Client returns the result to the server
    ///
    /// - Parameters:
    ///   - messages: The conversation history to send to the LLM
    ///   - modelPreferences: Model selection preferences
    ///   - systemPrompt: Optional system prompt
    ///   - includeContext: What MCP context to include
    ///   - temperature: Controls randomness (0.0 to 1.0)
    ///   - maxTokens: Maximum tokens to generate
    ///   - stopSequences: Array of sequences that stop generation
    ///   - _meta: Optional request metadata
    /// - Returns: The sampling result containing the model used, stop reason, role, and content
    /// - Throws: MCPError if the request fails
    /// - SeeAlso: https://modelcontextprotocol.io/docs/concepts/sampling#how-sampling-works
    public func requestSampling(
        key: String = "sampling",
        messages: [Sampling.Message],
        modelPreferences: Sampling.ModelPreferences? = nil,
        systemPrompt: String? = nil,
        includeContext: Sampling.ContextInclusion? = nil,
        temperature: Double? = nil,
        maxTokens: Int,
        stopSequences: [String]? = nil,
        _meta: Metadata? = nil
    ) async throws -> CreateSamplingMessage.Result {
        guard connection != nil else {
            throw MCPError.internalError("Server connection not initialized")
        }

        try requireClientCapability(\.sampling, "sampling", required: .init(sampling: .init()))

        let request = CreateSamplingMessage.request(
            .init(
                messages: messages,
                modelPreferences: modelPreferences,
                systemPrompt: systemPrompt,
                includeContext: includeContext,
                temperature: temperature,
                maxTokens: maxTokens,
                stopSequences: stopSequences,
                _meta: _meta
            )
        )

        return try await roundTrip(key: key, request: request)
    }

    // MARK: - Elicitation

    /// Request user input from the client using form-based elicitation
    ///
    /// Elicitation allows servers to request user input during operations.
    /// This is useful for collecting user feedback, confirmations, or data
    /// that the server needs but doesn't have.
    ///
    /// The flow:
    /// 1. Server requests elicitation with a message and optional schema
    /// 2. Client displays the request to the user
    /// 3. User provides input or declines
    /// 4. Client returns the result to the server
    ///
    /// - Parameters:
    ///   - message: The message to display to the user
    ///   - mode: The elicitation mode (form or url)
    ///   - requestedSchema: Optional JSON schema describing the expected response
    ///   - _meta: Optional request metadata
    /// - Returns: The elicitation result containing the action and optional content
    /// - Throws: MCPError if the request fails
    /// - SeeAlso: https://modelcontextprotocol.io/docs/concepts/elicitation
    public func requestElicitation(
        key: String = "elicitation",
        message: String,
        requestedSchema: Elicitation.RequestSchema,
        mode: Elicitation.Mode? = nil,
        _meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        guard connection != nil else {
            throw MCPError.internalError("Server connection not initialized")
        }

        try requireClientCapability(
            \.elicitation, "elicitation", required: .init(elicitation: .init()))

        let request = CreateElicitation.request(
            .form(
                .init(
                    message: message,
                    mode: mode,
                    requestedSchema: requestedSchema,
                    _meta: _meta
                )
            )
        )

        return try await roundTrip(key: key, request: request)
    }

    /// Request user input from the client using URL-based elicitation
    ///
    /// URL-based elicitation directs the user to an external URL for authentication
    /// or data collection. This is useful for OAuth flows or other web-based input.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user
    ///   - url: The URL to direct the user to
    ///   - elicitationId: Unique identifier for this elicitation
    ///   - _meta: Optional request metadata
    /// - Returns: The elicitation result containing the action and optional content
    /// - Throws: MCPError if the request fails
    /// - SeeAlso: https://modelcontextprotocol.io/docs/concepts/elicitation
    public func requestElicitation(
        key: String = "elicitation",
        message: String,
        url: String,
        elicitationId: String,
        _meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        guard connection != nil else {
            throw MCPError.internalError("Server connection not initialized")
        }

        try requireClientCapability(
            \.elicitation, "elicitation", required: .init(elicitation: .init()))

        let request = CreateElicitation.request(
            .url(
                .init(
                    message: message,
                    url: url,
                    elicitationId: elicitationId,
                    _meta: _meta
                )
            )
        )

        return try await roundTrip(key: key, request: request)
    }

    // MARK: - Logging

    /// Send a log message notification to connected clients.
    ///
    /// Servers that declare the `logging` capability can send structured log messages
    /// to clients. The client controls which severity levels it wants to receive via
    /// the `logging/setLevel` request.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message
    ///   - logger: Optional logger name to identify the source
    ///   - data: Arbitrary JSON-serializable data for the log message
    /// - Throws: MCPError if the server is not connected
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging/
    public func log(
        level: LogLevel,
        logger: String? = nil,
        data: Value
    ) async throws {
        let notification = LogMessageNotification.message(
            .init(level: level, logger: logger, data: data)
        )
        try await notify(notification)
    }

    /// Send a log message notification with codable data.
    ///
    /// Convenience method that encodes data to JSON before sending.
    ///
    /// - Parameters:
    ///   - level: The severity level of the log message
    ///   - logger: Optional logger name to identify the source
    ///   - data: Any codable data for the log message
    /// - Throws: MCPError if the server is not connected or encoding fails
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging/
    public func log<T: Codable>(
        level: LogLevel,
        logger: String? = nil,
        data: T
    ) async throws {
        let value = try Value(data)
        try await log(level: level, logger: logger, data: value)
    }

    // MARK: - Roots

    /// Request the list of roots from the connected client
    ///
    /// Roots define filesystem boundaries that servers can operate within.
    /// The client must have declared the `roots` capability and registered
    /// a roots handler for this to work.
    ///
    /// - Returns: Array of Root objects representing accessible directories/files
    /// - Throws: MCPError if the client doesn't support roots or request fails
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
    public func listRoots(key: String = "roots") async throws -> [Root] {
        guard connection != nil else {
            throw MCPError.internalError("Server connection not initialized")
        }

        try requireClientCapability(\.roots, "roots", required: .init(roots: .init()))

        let request = ListRoots.request()
        return try await roundTrip(key: key, request: request).roots
    }

    /// A JSON-RPC batch containing multiple requests and/or notifications
    struct Batch: Sendable {
        /// An item in a JSON-RPC batch
        enum Item: Sendable {
            case request(Request<AnyMethod>)
            case notification(Message<AnyNotification>)

        }

        var items: [Item]

        init(items: [Item]) {
            self.items = items
        }
    }

    /// Process a batch of requests and/or notifications
    private func handleBatch(_ batch: Batch) async throws {
        await logger?.trace("Processing batch request", metadata: ["size": "\(batch.items.count)"])

        if batch.items.isEmpty {
            // Empty batch is invalid according to JSON-RPC spec
            let error = MCPError.invalidRequest("Batch array must not be empty")
            let response = AnyMethod.response(id: .random, error: error)
            try await send(response)
            return
        }

        // Process each item in the batch and collect responses
        var responses: [Response<AnyMethod>] = []

        for item in batch.items {
            do {
                switch item {
                case .request(let request):
                    // For batched requests, collect responses instead of sending immediately
                    if let response = try await handleRequest(request, sendResponse: false) {
                        responses.append(response)
                    }

                case .notification(let notification):
                    // Handle notification (no response needed)
                    try await handleMessage(notification)
                }
            } catch {
                // Only add errors to response for requests (notifications don't have responses)
                if case .request(let request) = item {
                    let mcpError =
                        error as? MCPError ?? MCPError.internalError(error.localizedDescription)
                    responses.append(AnyMethod.response(id: request.id, error: mcpError))
                }
            }
        }

        // Send collected responses if any
        if !responses.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let responseData = try encoder.encode(responses)

            guard let connection = connection else {
                throw MCPError.internalError("Server connection not initialized")
            }

            try await connection.send(responseData)
        }
    }

    // MARK: - Request and Message Handling

    /// Handle a request and either send the response immediately or return it
    ///
    /// - Parameters:
    ///   - request: The request to handle
    ///   - sendResponse: Whether to send the response immediately (true) or return it (false)
    /// - Returns: The response when sendResponse is false
    private func handleRequest(_ request: Request<AnyMethod>, sendResponse: Bool = true)
        async throws -> Response<AnyMethod>?
    {
        // Check if this is a pre-processed error request (empty method)
        if request.method.isEmpty && !sendResponse {
            // This is a placeholder for an invalid request that couldn't be parsed in batch mode
            return AnyMethod.response(
                id: request.id,
                error: MCPError.invalidRequest("Invalid batch item format")
            )
        }

        await logger?.trace(
            "Processing request",
            metadata: [
                "method": "\(request.method)",
                "id": "\(request.id)",
            ])

        // A method this revision removed is refused, never served. Answering it would
        // be exactly the backward compatibility a forward-only revision exists to end,
        // and a client that got an answer would have no way to know it was talking to
        // the wrong protocol.
        if MCP20.removedMethods.contains(request.method) {
            let error = MCPError.methodNotFound(
                "\(request.method) was removed in MCP \(Version.current); this server does not downgrade")
            return try await respond(AnyMethod.response(id: request.id, error: error), send: sendResponse)
        }

        // Find handler for method name
        guard let handler = methodHandlers[request.method] else {
            let error = MCPError.methodNotFound("Unknown method: \(request.method)")
            return try await respond(AnyMethod.response(id: request.id, error: error), send: sendResponse)
        }

        // A method whose capability this server did not advertise is `-32601`, the same
        // as an unknown method — the spec treats "gated behind a capability the server
        // did not advertise" as method-not-found. Enforcing it here is what keeps
        // `server/discover` honest: what is advertised and what is dispatched cannot
        // drift apart, because they are read from the same value.
        if let missing = undeclaredCapability(for: request.method) {
            let error = MCPError.methodNotFound(
                "\(request.method) requires the \(missing) capability, which this server does not advertise")
            return try await respond(AnyMethod.response(id: request.id, error: error), send: sendResponse)
        }

        // Ask the transport for the originating HTTP request so handlers can observe
        // headers/auth via `Server.currentHandlerContext?.httpContext`. Transports
        // that don't carry HTTP context (stdio, in-memory) don't conform.
        let httpContext = await (connection as? any HTTPContextProviding)?
            .httpRequestContext(for: request.id)
        // `_meta` has already been validated by the HTTP transport, which can compare
        // it against the headers. Re-reading it here (without a header to compare to)
        // is what makes the same information available on stdio and in-memory
        // transports, where there are no headers at all.
        let requestMeta = try? RequestMeta.validating(params: request.params, headerVersion: nil).get()
        let handlerContext = HandlerContext(
            id: request.id,
            httpContext: httpContext,
            requestMeta: requestMeta,
            inputResponses: InputResponses.from(params: request.params))

        // Create a task to handle the request with cancellation support.
        // Set currentHandlerContext as a task local so handlers see it.
        var handlerTask: Task<Response<AnyMethod>, Error>!
        Server.$currentHandlerContext.withValue(handlerContext) {
            handlerTask = Task<Response<AnyMethod>, Error> {
                do {
                    // Check if task was cancelled before starting
                    try Task.checkCancellation()

                    // Handle request and get response
                    let response = try await handler(request)
                    return response
                } catch is CancellationError {
                    // Request was cancelled, don't send a response per MCP spec
                    await logger?.debug(
                        "Request cancelled",
                        metadata: ["id": "\(request.id)", "method": "\(request.method)"]
                    )
                    throw CancellationError()
                } catch let ask as InputRequiredSignal {
                    // Rethrow, do NOT wrap. An MRTR ask is not a failure, and the
                    // wrapping below would turn it into `-32603 internal error` before
                    // the dispatcher could recognise it — which is exactly what
                    // happened: every input_required scenario failed with
                    // "Internal error ... InputRequiredSignal error 1".
                    throw ask
                } catch {
                    let mcpError =
                        error as? MCPError ?? MCPError.internalError(error.localizedDescription)
                    return AnyMethod.response(id: request.id, error: mcpError)
                }
            }
        }

        // Store the handler task for potential cancellation
        pendingRequestTasks[request.id] = handlerTask

        // Ensure cleanup happens regardless of success or failure — but only of THIS
        // request's entry. Sending the response frees the id in the transport, and a
        // newer request reusing it can register its own task here before this runs;
        // removing that entry would make the newer request uncancellable.
        defer {
            if pendingRequestTasks[request.id] == handlerTask {
                pendingRequestTasks.removeValue(forKey: request.id)
            }
            // A listen stream lives exactly as long as its request: the transport ends
            // the stream when the request is answered or abandoned, so its filter is
            // forgotten at the same moment. Request ids are minted per exchange and
            // never reused, so a later listen never overwrites the entry — without this,
            // every listen would leave one behind for good.
            if request.method == SubscriptionsListen.name {
                listenStreams.removeValue(forKey: request.id)
            }
        }

        do {
            let response = try await handlerTask.value
            let stamped = stamping(
                response, method: request.method, cacheHint: handlerContext.cache.hint)
            return try await respond(stamped, send: sendResponse)
        } catch is CancellationError {
            // Request was cancelled, don't send a response per MCP spec. A transport that
            // parked an exchange for this id must still end it, or the exchange hangs and
            // the id stays taken for every caller. The handler has finished by now, so
            // nothing can answer late into a newer request that reuses the id.
            await (connection as? any InFlightRequestAbandoning)?.abandon(request.id)
            return nil
        } catch let ask as InputRequiredSignal {
            // Not a failure: the handler is asking the client for something. In this
            // revision that travels as a SUCCESSFUL result whose `resultType` is
            // `input_required`, because there is no server→client request channel left
            // to ask on. Encoding it as an error would tell the client the call failed.
            return try await respond(ask.response(id: request.id), send: sendResponse)
        } catch {
            // This should not happen as errors are caught in the task
            let mcpError = error as? MCPError ?? MCPError.internalError(error.localizedDescription)
            return try await respond(AnyMethod.response(id: request.id, error: mcpError), send: sendResponse)
        }
    }

    /// Send `response` or hand it back, depending on whether the caller is dispatching
    /// a single request or assembling a batch.
    ///
    /// Every exit from ``handleRequest`` used to repeat this four-line dance; the
    /// repetition is how the result-stamping step went missing from some paths in the
    /// first place.
    private func respond(
        _ response: Response<AnyMethod>,
        send sendResponse: Bool
    ) async throws -> Response<AnyMethod>? {
        if sendResponse {
            try await send(response)
            return nil
        }
        return response
    }

    /// Add the fields MCP 2026-07-28 requires on a successful result.
    ///
    /// Errors pass through untouched — `resultType` belongs to `Result`, and a
    /// JSON-RPC error object has no such member.
    private func stamping(
        _ response: Response<AnyMethod>,
        method: String,
        cacheHint: CacheHint?
    ) -> Response<AnyMethod> {
        guard case .success(let value) = response.result else { return response }
        return Response(
            id: response.id,
            result: ResultEnvelope.stamp(
                value, method: method, cacheHint: cacheHint, serverInfo: serverInfo))
    }

    /// The server capability `method` needs but this server does not advertise, if any.
    private func undeclaredCapability(for method: String) -> String? {
        switch method {
        case ListTools.name, CallTool.name:
            return capabilities.tools == nil ? "tools" : nil
        case ListPrompts.name, GetPrompt.name:
            return capabilities.prompts == nil ? "prompts" : nil
        case ListResources.name, ReadResource.name, ListResourceTemplates.name:
            return capabilities.resources == nil ? "resources" : nil
        case Complete.name:
            return capabilities.completions == nil ? "completions" : nil
        default:
            // `server/discover`, `subscriptions/listen` and cancellation are protocol
            // surface, not capabilities — they are never gated.
            return nil
        }
    }

    private func handleMessage(_ message: Message<AnyNotification>) async throws {
        await logger?.trace(
            "Processing notification",
            metadata: ["method": "\(message.method)"])

        // Find notification handlers for this method
        guard let handlers = notificationHandlers[message.method] else { return }

        // Convert notification parameters to concrete type and call handlers
        for handler in handlers {
            do {
                try await handler(message)
            } catch {
                await logger?.error(
                    "Error handling notification",
                    metadata: [
                        "method": "\(message.method)",
                        "error": "\(error)",
                    ])
            }
        }
    }

    private func handleResponse(_ response: Response<AnyMethod>) async {
        if let pendingRequest = self.removePendingResponse(id: response.id) {
            switch response.result {
            case .success(let value):
                pendingRequest.resume(returning: value)
            case .failure(let error):
                pendingRequest.resume(throwing: error)
            }
        } else {
            await logger?.warning(
                "Received response for unknown request",
                metadata: ["id": "\(response.id)"]
            )
        }
    }

    /// Require a client capability that THIS request declared.
    ///
    /// The check is per-request because the declaration is per-request: the spec
    /// forbids inferring capabilities from an earlier call. A request that did not
    /// declare what the server needs gets `-32021`, whose `data.requiredCapabilities`
    /// tells the client exactly what to declare on the retry — a distinct code from
    /// `-32601`, because "you can't do this" and "I can't do this" are different
    /// problems with different fixes.
    func requireClientCapability<T>(
        _ keyPath: KeyPath<Client.Capabilities, T?>,
        _ name: String,
        required: Client.Capabilities
    ) throws {
        // Called from outside a handler there is nothing to check — and blaming the
        // caller's capabilities would be misleading. `roundTrip` raises the accurate
        // error for that case, so this one steps aside.
        guard Server.currentHandlerContext != nil else { return }
        let declared = Server.currentHandlerContext?.requestMeta?.clientCapabilities
        guard let declared, declared[keyPath: keyPath] != nil else {
            throw MCPError.missingRequiredClientCapability(
                message: "This request requires the client \(name) capability",
                requiredCapabilities: required)
        }
    }

    private func registerDefaultHandlers() {
        // `server/discover` is a MUST to implement — and, just as importantly, never a
        // precondition. A server that refuses work until discover has been called has
        // rebuilt `initialize` under a new name.
        //
        // The capabilities it reports are `self.capabilities`, the same value
        // `undeclaredCapability(for:)` gates dispatch on, so what is advertised and
        // what is served cannot disagree.
        withMethodHandler(Discover.self) { [weak self] _ in
            guard let self else { throw MCPError.internalError("Server was deallocated") }
            return Discover.Result(
                supportedVersions: Array(Version.supported),
                capabilities: await self.capabilities,
                instructions: self.instructions
            )
        }

        // `subscriptions/listen` replaces the standalone GET SSE stream and
        // `resources/subscribe`. The handler's job is only to record what the stream
        // opted into and acknowledge it; the transport keeps the response open.
        withMethodHandler(SubscriptionsListen.self) { [weak self] params in
            guard let self else { throw MCPError.internalError("Server was deallocated") }
            guard let id = Server.currentHandlerContext?.id else {
                throw MCPError.internalError("subscriptions/listen dispatched without a request id")
            }
            let honoured = params.notifications.honoured(given: await self.capabilities)
            await self.openListenStream(id: id, filter: honoured)
            return SubscriptionsListen.Result(subscriptionID: id, serverInfo: self.serverInfo)
        }
    }

    /// Record a live listen stream and acknowledge it.
    ///
    /// The acknowledgement MUST be the first message carrying this subscription's id,
    /// so it is sent here, before the filter can admit anything else.
    private func openListenStream(id: ID, filter: SubscriptionsListen.Filter) async {
        listenStreams[id] = filter
        let ack = Message<SubscriptionsAcknowledgedNotification>(
            method: SubscriptionsAcknowledgedNotification.name,
            params: .init(notifications: filter, subscriptionID: id))
        try? await notify(ack)
    }

    /// Forget a listen stream. Called when its transport channel goes away.
    public func closeListenStream(id: ID) {
        listenStreams.removeValue(forKey: id)
    }

    /// The live listen streams that opted into `method`.
    ///
    /// A notification is delivered only to streams that asked for its type: *"the
    /// server MUST NOT send notification types the client has not explicitly
    /// requested"*. Broadcasting to every stream would be the easy implementation and
    /// a conformance failure.
    public func listenStreams(admitting method: String) -> [ID] {
        listenStreams.filter { $0.value.admits(notification: method) }.map(\.key)
    }

    /// The live listen streams subscribed to `uri`.
    public func listenStreams(admittingResource uri: String) -> [ID] {
        listenStreams
            .filter { $0.value.admits(notification: ResourceUpdatedNotification.name)
                && $0.value.admits(resourceURI: uri) }
            .map(\.key)
    }

    /// Cancel and remove a pending request task
    private func removePendingRequest(id: ID) -> Task<Response<AnyMethod>, Error>? {
        pendingRequestTasks.removeValue(forKey: id)
    }

    private func registerCancellationHandler() {
        onNotification(CancelledNotification.self) { [weak self] message in
            guard let self = self else { return }

            let requestId = message.params.requestId
            let reason = message.params.reason

            await self.logger?.debug(
                "Received cancellation notification",
                metadata: [
                    "requestId": requestId.map { "\($0)" } ?? "none",
                    "reason": reason.map { "\($0)" } ?? "none",
                ]
            )

            guard let requestId = requestId else {
                await self.logger?.warning(
                    "Received cancellation notification with no requestId (violates spec MUST)",
                    metadata: ["reason": reason.map { "\($0)" } ?? "none"]
                )
                return
            }

            // Cancel the pending request task if it exists and remove from tracking
            if let task = await self.removePendingRequest(id: requestId) {
                task.cancel()
                await self.logger?.debug(
                    "Cancelled request",
                    metadata: ["requestId": "\(requestId)"]
                )
            } else {
                // Request may have already completed or is unknown
                // Per MCP spec, we should ignore this gracefully
                await self.logger?.trace(
                    "Cancellation notification for unknown or completed request",
                    metadata: ["requestId": "\(requestId)"]
                )
            }
        }
    }

    /// Cancel a request by sending a CancelledNotification to the client.
    ///
    /// This is used when the server needs to cancel an in-progress request it made to the client
    /// (e.g., a sampling request).
    ///
    /// According to the MCP specification, cancellation is advisory:
    /// - The client SHOULD stop processing and free resources
    /// - The client MAY ignore the cancellation if the request is unknown, already completed,
    ///   or cannot be cancelled
    /// - The server SHOULD ignore any response that arrives after cancellation
    ///
    /// - Parameters:
    ///   - requestID: The ID of the request to cancel
    ///   - reason: An optional human-readable reason for the cancellation
    /// - Throws: MCPError if the notification cannot be sent
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
    public func cancelRequest(_ requestID: ID, reason: String? = nil) async throws {
        // Send cancellation notification to client
        let notification = CancelledNotification.message(
            .init(requestId: requestID, reason: reason)
        )
        try await notify(notification)
    }
}

extension Server.Batch: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        var items: [Item] = []
        for item in try container.decode([Value].self) {
            let data = try encoder.encode(item)
            try items.append(decoder.decode(Item.self, from: data))
        }

        self.items = items
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(items)
    }
}

extension Server.Batch.Item: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Check if it's a request (has id) or notification (no id)
        if container.contains(.id) {
            self = .request(try Request<AnyMethod>(from: decoder))
        } else {
            self = .notification(try Message<AnyNotification>(from: decoder))
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .request(let request):
            try request.encode(to: encoder)
        case .notification(let notification):
            try notification.encode(to: encoder)
        }
    }
}
