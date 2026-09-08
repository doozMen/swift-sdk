import Foundation
import MCP

/// The diagnostic fixtures the conformance harness looks for when it exercises
/// Multi-Round Tool Requests (SEP-2322).
///
/// These are written against the harness's documented shapes rather than through the
/// SDK's `requestSampling`/`requestElicitation` helpers, because the harness checks the
/// exact `inputRequests` keys and methods — `capital_question`, `user_name`, `step1` —
/// and a fixture that produced its own key names would be testing the wrong thing.
enum MRTRFixtures {
    /// The tools the harness drives, in the order it lists them.
    static let tools: [Tool] = [
        Tool(
            name: "test_input_required_result_elicitation",
            description: "Round 1 asks the client to elicit a name; round 2 greets it",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_sampling",
            description: "Round 1 asks the client to sample an answer; round 2 returns it",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_list_roots",
            description: "Round 1 asks the client for its roots; round 2 reports them",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_request_state",
            description: "Round-trips an opaque requestState and validates it",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_multiple_inputs",
            description: "Asks for elicitation, sampling and roots in one result",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_multi_round",
            description: "Two rounds of elicitation with evolving requestState",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_tampered_state",
            description: "Signs its requestState and rejects a tampered one",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_input_required_result_capabilities",
            description: "Asks only for the input the client's capabilities admit",
            inputSchema: .object(["type": "object", "properties": [:]])),
        Tool(
            name: "test_missing_capability",
            description: "Requires the client sampling capability; rejects with -32021 without it",
            inputSchema: .object(["type": "object", "properties": [:]])),
    ]

    static let toolNames: Set<String> = Set(tools.map(\.name))

    // MARK: - Input request builders

    /// An `elicitation/create` input request.
    ///
    /// `jsonrpc` and `id` are included even though the harness's documented example
    /// omits them: the schema's `ElicitRequest` requires both, and a wire-schema check
    /// against the full result would fail without them. Extra keys are ignored by a
    /// structural check; missing required ones are not.
    static func elicit(_ message: String, property: String, type: String = "string") -> Value {
        .object([
            "jsonrpc": .string("2.0"),
            "id": .string("elicit-\(property)"),
            "method": .string("elicitation/create"),
            "params": .object([
                "message": .string(message),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object([property: .object(["type": .string(type)])]),
                    "required": .array([.string(property)]),
                ]),
            ]),
        ])
    }

    static func sample(_ prompt: String, maxTokens: Int) -> Value {
        .object([
            "jsonrpc": .string("2.0"),
            "id": .string("sample"),
            "method": .string("sampling/createMessage"),
            "params": .object([
                "messages": .array([
                    .object([
                        "role": .string("user"),
                        "content": .object([
                            "type": .string("text"), "text": .string(prompt),
                        ]),
                    ])
                ]),
                "maxTokens": .int(maxTokens),
            ]),
        ])
    }

    static let listRoots: Value = .object([
        "jsonrpc": .string("2.0"),
        "id": .string("roots"),
        "method": .string("roots/list"),
        "params": .object([:]),
    ])

    // MARK: - requestState integrity

    /// A tamper-evident `requestState`.
    ///
    /// `requestState` is the server's ONLY memory of a multi-round exchange — there is
    /// no session to hold it — so it travels through the client and comes back. Signing
    /// it is not belt-and-braces: an unsigned state is a value the caller can rewrite
    /// to resume someone else's exchange, or to skip a round the server has not run.
    /// A process-lifetime key is enough here because the state is short-lived.
    private static let signingKey = "conformance-fixture-key"

    static func sign(_ payload: String) -> String {
        "\(payload).\(digest(payload))"
    }

    /// The payload, or `nil` if the signature does not match — which is the answer to
    /// "was this tampered with", not an error to be logged and ignored.
    static func verify(_ state: String) -> String? {
        guard let dot = state.lastIndex(of: "."),
            case let payload = String(state[state.startIndex..<dot]),
            case let mac = String(state[state.index(after: dot)...]),
            mac == digest(payload)
        else { return nil }
        return payload
    }

    private static func digest(_ payload: String) -> String {
        // Not a cryptographic MAC — a fixture only has to be tamper-EVIDENT, and
        // pulling CryptoKit in for a test server would make the fixture the least
        // portable file in the package. A real server should use HMAC-SHA256.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Array((signingKey + payload).utf8) {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - Dispatch

    /// Handle one of the MRTR fixture tools, or return `nil` if `name` is not one.
    static func handle(name: String, answers: InputResponses?) throws -> CallTool.Result? {
        switch name {
        case "test_input_required_result_elicitation":
            guard let answers, let reply = answers.inputResponses["user_name"] else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: ["user_name": elicit("What is your name?", property: "name")]))
            }
            return text("Hello, \(string(reply, field: "name") ?? "friend")!")

        case "test_input_required_result_sampling":
            guard let answers, let reply = answers.inputResponses["capital_question"] else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: [
                            "capital_question": sample("What is the capital of France?", maxTokens: 100)
                        ]))
            }
            return text(sampledText(reply) ?? "No response")

        case "test_input_required_result_list_roots":
            guard let answers, let reply = answers.inputResponses["client_roots"] else {
                throw Server.requiringInput(
                    InputRequiredResult(inputRequests: ["client_roots": listRoots]))
            }
            var count = 0
            if case .object(let fields) = reply, case .array(let roots) = fields["roots"] {
                count = roots.count
            }
            return text("Client reported \(count) root(s)")

        case "test_input_required_result_request_state":
            guard let answers, answers.inputResponses["confirm"] != nil else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: ["confirm": elicit("Please confirm", property: "ok", type: "boolean")],
                        requestState: sign("confirm-round-1")))
            }
            guard let state = answers.requestState, verify(state) == "confirm-round-1" else {
                throw MCPError.invalidParams("requestState failed its integrity check")
            }
            return text("state-ok: requestState was echoed and validated")

        case "test_input_required_result_multiple_inputs":
            guard let answers, !answers.inputResponses.isEmpty else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: [
                            "user_name": elicit("What is your name?", property: "name"),
                            "greeting": sample("Generate a greeting", maxTokens: 50),
                            "client_roots": listRoots,
                        ],
                        requestState: sign("multi-input")))
            }
            return text("Received \(answers.inputResponses.count) input response(s)")

        case "test_input_required_result_multi_round":
            // Which round this is comes from the state, not from a counter the server
            // keeps — there is nowhere to keep one, and inferring it from which answers
            // are present would let a client skip a round by sending step2 first.
            let state = answers?.requestState.flatMap(verify)
            switch state {
            case nil:
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: ["step1": elicit("Step 1: What is your name?", property: "name")],
                        requestState: sign("round-1")))
            case "round-1":
                guard answers?.inputResponses["step1"] != nil else {
                    throw MCPError.invalidParams("round 2 requires the step1 response")
                }
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: [
                            "step2": elicit("Step 2: What is your favorite color?", property: "color")
                        ],
                        requestState: sign("round-2")))
            case "round-2":
                guard answers?.inputResponses["step2"] != nil else {
                    throw MCPError.invalidParams("round 3 requires the step2 response")
                }
                return text("Multi-round complete")
            default:
                throw MCPError.invalidParams("unrecognised requestState")
            }

        case "test_input_required_result_tampered_state":
            guard let answers, let state = answers.requestState else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: ["confirm": elicit("Please confirm", property: "ok", type: "boolean")],
                        requestState: sign("tamper-check")))
            }
            guard verify(state) != nil else {
                throw MCPError.invalidParams(
                    "requestState integrity check failed: the state was modified in transit")
            }
            return text("state-ok")

        case "test_input_required_result_capabilities":
            // Ask only for what THIS request declared. The declaration is per-request
            // in 2026-07-28, so a server that remembered an earlier one would ask for
            // input the caller cannot supply.
            let declared = Server.currentHandlerContext?.requestMeta?.clientCapabilities
            guard let answers, !answers.inputResponses.isEmpty else {
                var asks: [String: Value] = [:]
                if declared?.sampling != nil {
                    asks["greeting"] = sample("Generate a greeting", maxTokens: 50)
                }
                if declared?.elicitation != nil {
                    asks["user_name"] = elicit("What is your name?", property: "name")
                }
                if declared?.roots != nil {
                    asks["client_roots"] = listRoots
                }
                guard !asks.isEmpty else {
                    throw MCPError.missingRequiredClientCapability(
                        message: "This tool needs at least one of sampling, elicitation or roots",
                        requiredCapabilities: .init(sampling: .init()))
                }
                throw Server.requiringInput(InputRequiredResult(inputRequests: asks))
            }
            return text("Honoured \(answers.inputResponses.count) declared capability response(s)")

        case "test_missing_capability":
            // The point of this fixture is the REFUSAL: a client that did not declare
            // sampling must get -32021 naming what it needs, not a result computed
            // some other way.
            guard Server.currentHandlerContext?.requestMeta?.clientCapabilities.sampling != nil
            else {
                throw MCPError.missingRequiredClientCapability(
                    message: "test_missing_capability requires the client sampling capability",
                    requiredCapabilities: .init(sampling: .init()))
            }
            guard let answers, let reply = answers.inputResponses["capability_probe"] else {
                throw Server.requiringInput(
                    InputRequiredResult(
                        inputRequests: ["capability_probe": sample("Probe", maxTokens: 10)]))
            }
            return text(sampledText(reply) ?? "probe answered")

        default:
            return nil
        }
    }

    /// The `input_required` half of the `prompts/get` fixture, proving the mechanism is
    /// not specific to `tools/call`.
    static func prompt(answers: InputResponses?) throws -> GetPrompt.Result {
        guard let answers, let reply = answers.inputResponses["user_context"] else {
            throw Server.requiringInput(
                InputRequiredResult(
                    inputRequests: [
                        "user_context": elicit(
                            "What context should the prompt use?", property: "context")
                    ]))
        }
        let context = string(reply, field: "context") ?? "unspecified"
        return .init(
            description: "Prompt built from elicited context",
            messages: [.user(.text(text: "Using context: \(context)"))])
    }

    // MARK: - Small helpers

    private static func text(_ body: String) -> CallTool.Result {
        .init(content: [.text(text: body, annotations: nil, _meta: nil)], isError: false)
    }

    /// A field of an `ElicitResult`'s `content`.
    private static func string(_ reply: Value, field: String) -> String? {
        guard case .object(let fields) = reply,
            case .object(let content) = fields["content"],
            case .string(let value) = content[field]
        else { return nil }
        return value
    }

    /// The text of a `CreateMessageResult`, whose `content` is a single block rather
    /// than an array.
    private static func sampledText(_ reply: Value) -> String? {
        guard case .object(let fields) = reply else { return nil }
        if case .object(let content) = fields["content"], case .string(let text) = content["text"] {
            return text
        }
        if case .array(let blocks) = fields["content"] {
            let texts = blocks.compactMap { block -> String? in
                guard case .object(let b) = block, case .string(let t) = b["text"] else { return nil }
                return t
            }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        return nil
    }
}
