/// Multi-Round Tool Requests (SEP-2322): how a server asks a client for something
/// mid-request now that there are no server-initiated requests.
///
/// The 2026-07-28 schema deletes `ServerRequest` outright. Sampling, roots and
/// elicitation did **not** go with it — they moved inside a *result*. A server that
/// needs one answers the client's own request with `resultType: "input_required"`,
/// carrying the requests it needs fulfilled plus an opaque `requestState`. The client
/// fulfils them and retries the ORIGINAL request with the responses and the same
/// state, and the exchange continues from there.
///
/// This is why the round trip behaves identically over stdio and HTTP, and why a
/// server no longer needs a channel back to the client at all.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/
public struct InputRequiredResult: Hashable, Codable, Sendable {
    /// Always ``ResultType/inputRequired`` — it is what marks this result.
    public var resultType: ResultType
    /// Server-assigned key → the request the client must fulfil. Keys are echoed back
    /// in ``InputResponses`` so a server can correlate several outstanding asks.
    public var inputRequests: [String: Value]?
    /// Opaque state the client MUST return verbatim on the retry.
    ///
    /// It is the server's only memory of the exchange — there is no session to hold it
    /// — so a server SHOULD make it tamper-evident rather than trusting it back.
    public var requestState: String?
    public var _meta: Value?

    public init(
        inputRequests: [String: Value]? = nil,
        requestState: String? = nil,
        _meta: Value? = nil
    ) {
        self.resultType = .inputRequired
        self.inputRequests = inputRequests
        self.requestState = requestState
        self._meta = _meta
    }

    /// Ask the client to fulfil one typed request.
    ///
    /// - Parameters:
    ///   - key: the correlation key the client returns in its `inputResponses`.
    ///   - request: a `CreateSamplingMessage`, `ListRoots` or `Elicit` request — the
    ///     three `InputRequest` alternatives in the schema.
    public static func asking<M: Method>(
        key: String,
        request: Request<M>,
        requestState: String? = nil
    ) throws -> InputRequiredResult {
        InputRequiredResult(
            inputRequests: [key: try Value(request)],
            requestState: requestState
        )
    }
}

/// The client's side of the round trip: the responses, plus the state it was given.
///
/// A retry arrives as the *same* method as the original request with these extra
/// params, which is why a handler has to look for them rather than register a
/// separate method.
public struct InputResponses: Hashable, Codable, Sendable {
    /// Correlation key → the client's result for that request.
    public var inputResponses: [String: Value]
    /// The state the server issued, returned verbatim.
    public var requestState: String?

    public init(inputResponses: [String: Value] = [:], requestState: String? = nil) {
        self.inputResponses = inputResponses
        self.requestState = requestState
    }

    /// Read the MRTR fields out of a request's `params`, if it is a retry.
    ///
    /// Returns `nil` for a first attempt, so a handler can branch on presence rather
    /// than on a flag it would have to thread through itself.
    public static func from(params: Value?) -> InputResponses? {
        guard case .object(let fields) = params else { return nil }
        var state: String?
        if case .string(let s) = fields["requestState"] { state = s }
        guard case .object(let responses) = fields["inputResponses"] else {
            // `requestState` alone is still a retry — the spec allows an
            // InputRequiredResult carrying only state, so its echo must round-trip.
            return state.map { InputResponses(requestState: $0) }
        }
        return InputResponses(inputResponses: responses, requestState: state)
    }
}


/// Thrown by a method handler to ask the client for input.
///
/// A `throw` is the right shape even though this is not a failure: the handler's return
/// type is its own typed `Result`, which has no room for an `input_required` payload,
/// and threading an either-or return through every handler signature would put MRTR in
/// the way of every method that never uses it. The dispatcher catches this and emits a
/// SUCCESSFUL response whose `resultType` is `input_required`.
package struct InputRequiredSignal: Swift.Error {
    package let result: InputRequiredResult

    package init(result: InputRequiredResult) {
        self.result = result
    }

    /// The JSON-RPC response carrying this ask.
    func response(id: ID) throws -> Response<AnyMethod> {
        Response(id: id, result: try Value(result))
    }
}


extension Server {
    /// Turn an ``InputRequiredResult`` into something a handler can `throw`.
    ///
    /// A handler's return type is its own typed `Result`, which has no room for an
    /// `input_required` payload — so asking the client for something is expressed as a
    /// throw, and the dispatcher converts it into a SUCCESSFUL response whose
    /// `resultType` is `input_required`:
    ///
    /// ```swift
    /// guard let answers = Server.currentHandlerContext?.inputResponses else {
    ///     throw Server.requiringInput(
    ///         InputRequiredResult(inputRequests: ["user_name": ask], requestState: state))
    /// }
    /// ```
    ///
    /// For the common case — one sampling, elicitation or roots round trip — prefer
    /// `requestSampling`, `requestElicitation` or `listRoots`, which do both halves.
    public static func requiringInput(_ result: InputRequiredResult) -> any Swift.Error {
        InputRequiredSignal(result: result)
    }
}
