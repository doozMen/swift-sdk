import Testing

import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

@testable import MCP

@Suite("Request Tests")
struct RequestTests {
    struct TestMethod: Method {
        struct Parameters: Codable, Hashable, Sendable {
            let value: String
        }
        struct Result: Codable, Hashable, Sendable {
            let success: Bool
        }
        static let name = "test.method"
    }

    struct EmptyMethod: Method {
        static let name = "empty.method"
    }

    @Test("Request initialization with parameters")
    func testRequestInitialization() throws {
        let id: ID = 1
        let params = CallTool.Parameters(name: "test-tool")
        let request = Request<CallTool>(id: id, method: CallTool.name, params: params)

        #expect(request.id == id)
        #expect(request.method == CallTool.name)
        #expect(request.params.name == "test-tool")
    }

    @Test("Request encoding and decoding")
    func testRequestEncodingDecoding() throws {
        let request = CallTool.request(id: 1, CallTool.Parameters(name: "test-tool"))

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(request)
        let decoded = try decoder.decode(Request<CallTool>.self, from: data)

        #expect(decoded.id == request.id)
        #expect(decoded.method == request.method)
        #expect(decoded.params.name == request.params.name)
    }

    @Test("Empty parameters request encoding")
    func testEmptyParametersRequestEncoding() throws {
        let request = EmptyMethod.request(id: 1)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(request)

        // Verify we can decode it back
        let decoded = try decoder.decode(Request<EmptyMethod>.self, from: data)
        #expect(decoded.id == request.id)
        #expect(decoded.method == request.method)
    }

    @Test("Empty parameters request decoding")
    func testEmptyParametersRequestDecoding() throws {
        // Create a minimal JSON string
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"empty.method"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<EmptyMethod>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == EmptyMethod.name)
    }

    @Test("NotRequired parameters request decoding - with params")
    func testNotRequiredParametersRequestDecodingWithParams() throws {
        // Test decoding when params field is present
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<Discover>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }

    /// Inverted, deliberately.
    ///
    /// This asserted that a `NotRequired`-parameters method decodes with `params`
    /// absent — true of `ping`, which it used to test. `DiscoverRequest` in
    /// 2026-07-28 lists `params` as REQUIRED even though it carries no arguments of
    /// its own, because `_meta` lives there. So an absent `params` is now a decode
    /// failure, and that is the property worth pinning.
    @Test("server/discover requires params to be PRESENT, even though it is empty")
    func testDiscoverRequiresParamsToBePresent() throws {
        let decoder = JSONDecoder()

        // No `params` at all.
        let absent = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover"}
            """
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<Discover>.self, from: absent.data(using: .utf8)!)
        }

        // `params: {}` is the correct minimum — empty, but present.
        let empty = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}
            """
        let decoded = try decoder.decode(Request<Discover>.self, from: empty.data(using: .utf8)!)
        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }

    @Test("NotRequired parameters request decoding - with null params")
    func testNotRequiredParametersRequestDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<Discover>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }

    @Test("Required parameters request decoding - missing params")
    func testRequiredParametersRequestDecodingMissingParams() throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"tools/call"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<CallTool>.self, from: data)
        }
    }

    @Test("Required parameters request decoding - null params")
    func testRequiredParametersRequestDecodingNullParams() throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"tools/call","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<CallTool>.self, from: data)
        }
    }

    @Test("Empty parameters request decoding - with null params")
    func testEmptyParametersRequestDecodingNullParams() throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"empty.method","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<EmptyMethod>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == EmptyMethod.name)
    }

    @Test("Empty parameters request decoding - with empty object params")
    func testEmptyParametersRequestDecodingEmptyParams() throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"empty.method","params":{}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<EmptyMethod>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == EmptyMethod.name)
    }

    /// Retargeted from `initialize`, which this revision removed.
    ///
    /// The property is what mattered, not the method: a request type with genuinely
    /// required parameters must REJECT a missing or null `params` rather than
    /// substituting defaults, because a server that defaults them would act on
    /// arguments the caller never sent.
    @Test("A method with required params rejects missing and null params")
    func testRequiredParamsRejectMissingAndNull() throws {
        let decoder = JSONDecoder()

        let missingParams = """
            {"jsonrpc":"2.0","id":"test-id","method":"tools/call"}
            """
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(
                Request<CallTool>.self, from: missingParams.data(using: .utf8)!)
        }

        let nullParams = """
            {"jsonrpc":"2.0","id":"test-id","method":"tools/call","params":null}
            """
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<CallTool>.self, from: nullParams.data(using: .utf8)!)
        }

        // `server/discover` is the mirror case the schema calls out: `params` MUST be
        // present but carries no fields of its own, so `{}` must decode cleanly.
        let emptyParams = """
            {"jsonrpc":"2.0","id":"test-id","method":"server/discover","params":{}}
            """
        let decoded = try decoder.decode(
            Request<Discover>.self, from: emptyParams.data(using: .utf8)!)
        #expect(decoded.method == Discover.name)
    }

    @Test("Invalid parameters request decoding")
    func testInvalidParametersRequestDecoding() throws {
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"invalid":"value"}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Request<CallTool>.self, from: data)
        }
    }

    @Test("NotRequired parameters request decoding")
    func testNotRequiredParametersRequestDecoding() throws {
        // Test with missing params
        let missingParams = """
            {"jsonrpc":"2.0","id":1,"method":"tools/list"}
            """
        let decoder = JSONDecoder()
        let decodedMissing = try decoder.decode(
            Request<ListTools>.self,
            from: missingParams.data(using: .utf8)!)
        #expect(decodedMissing.id == 1)
        #expect(decodedMissing.method == ListTools.name)
        #expect(decodedMissing.params.cursor == nil)

        // Test with null params
        let nullParams = """
            {"jsonrpc":"2.0","id":1,"method":"tools/list","params":null}
            """
        let decodedNull = try decoder.decode(
            Request<ListTools>.self,
            from: nullParams.data(using: .utf8)!)
        #expect(decodedNull.params.cursor == nil)

        // Test with empty object params
        let emptyParams = """
            {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}
            """
        let decodedEmpty = try decoder.decode(
            Request<ListTools>.self,
            from: emptyParams.data(using: .utf8)!)
        #expect(decodedEmpty.params.cursor == nil)

        // Test with provided cursor
        let withCursor = """
            {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"cursor":"next-page"}}
            """
        let decodedWithCursor = try decoder.decode(
            Request<ListTools>.self,
            from: withCursor.data(using: .utf8)!)
        #expect(decodedWithCursor.params.cursor == "next-page")
    }

    @Test("AnyRequest parameters request decoding - without params")
    func testAnyRequestParametersRequestDecodingWithoutParams() throws {
        // Test decoding when params field is missing
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover"}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AnyRequest.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }

    @Test("AnyRequest parameters request decoding - with null params")
    func testAnyRequestParametersRequestDecodingWithNullParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":null}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<Discover>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }
    
    @Test("AnyRequest parameters request decoding - with empty params")
    func testAnyRequestParametersRequestDecodingWithEmptyParams() throws {
        // Test decoding when params field is null
        let jsonString = """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}
            """
        let data = jsonString.data(using: .utf8)!

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Request<Discover>.self, from: data)

        #expect(decoded.id == 1)
        #expect(decoded.method == Discover.name)
    }
}
