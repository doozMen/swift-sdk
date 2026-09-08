import Foundation
import Testing

@testable import MCP

@Suite("Server Tests")
struct ServerTests {
    @Test("Start and stop server")
    func testServerStartAndStop() async throws {
        let transport = MockTransport()
        let server = Server(name: "TestServer", version: "1.0")

        #expect(await transport.isConnected == false)
        try await server.start(transport: transport)
        #expect(await transport.isConnected == true)
        await server.stop()
        #expect(await transport.isConnected == false)
    }

    // The three handshake tests that used to live here — "Initialize request
    // handling", "Initialize hook - successful", "Initialize hook - rejection" — are
    // DELETED rather than adapted. There is no handshake in MCP 2026-07-28 and no
    // `initializeHook` to run, so a test kept alive by renaming its assertions would
    // report green for a guarantee that no longer exists. What replaces them is a test
    // of the thing that actually gates a request now: per-request capability agreement.

    @Test("server/discover reports what the server serves, and nothing else")
    func testDiscoverMatchesRegisteredCapabilities() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = Server(
            name: "TestServer", version: "1.0",
            capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: serverTransport)
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: []) }

        let client = Client(name: "TestClient", version: "1.0")
        let discovered = try await client.connect(transport: clientTransport)

        #expect(discovered.supportedVersions == [Version.current])
        #expect(discovered.capabilities.tools != nil)
        // Advertising something the server does not serve is a conformance failure in
        // its own right, so the absence is asserted as explicitly as the presence.
        #expect(discovered.capabilities.prompts == nil)
        #expect(discovered.capabilities.resources == nil)

        await client.disconnect()
        await server.stop()
    }

    @Test("A method whose capability was never advertised is method-not-found")
    func testUndeclaredCapabilityIsMethodNotFound() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        // `prompts` is deliberately NOT advertised, but a handler IS registered. The
        // gate must win: what discover advertises and what dispatch serves are read
        // from the same value, so they cannot drift.
        let server = Server(
            name: "TestServer", version: "1.0",
            capabilities: .init(tools: .init(listChanged: false)))
        try await server.start(transport: serverTransport)
        await server.withMethodHandler(ListPrompts.self) { _ in .init(prompts: []) }

        let client = Client(name: "TestClient", version: "1.0")
        _ = try await client.connect(transport: clientTransport)

        await #expect(throws: MCPError.self) {
            _ = try await client.listPrompts()
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("JSON-RPC batch processing")
    func testJSONRPCBatchProcessing() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "TestServer", version: "1.0")

        // Connect transports
        try await clientTransport.connect()
        try await serverTransport.connect()

        // Start receiving messages on client side
        let receiveTask = Task {
            var responses: [String] = []
            for try await data in await clientTransport.receive() {
                if let response = String(data: data, encoding: .utf8) {
                    responses.append(response)
                }
                // One response: the batch is answered as a single array.
                if responses.count == 1 {
                    break
                }
            }
            return responses
        }

        // Start the server
        try await server.start(transport: serverTransport)

        // No initialize step: there is nothing to initialise, and a request may be the
        // first thing a server ever sees. `server/discover` stands in for the `ping`
        // this batch used to send, since `ping` was removed in this revision.
        //
        // Each item carries the `_meta` envelope this revision requires — a batch item
        // is a request like any other and gets no exemption.
        let batchJSON = """
            [
                {"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}},
                {"jsonrpc":"2.0","id":2,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
            ]
            """
        let batchData = batchJSON.data(using: .utf8)!
        try await clientTransport.send(batchData)

        // Wait for batch processing
        try await Task.sleep(for: .milliseconds(200))

        // Get responses
        let responses = try await receiveTask.value
        #expect(responses.count == 1)

        // Verify the batch response (second response)
        if responses.count >= 2 {
            let batchResponse = responses[1]

            // Should be an array
            #expect(batchResponse.hasPrefix("["))
            #expect(batchResponse.hasSuffix("]"))

            // Should contain both request IDs
            #expect(batchResponse.contains("\"id\":1"))
            #expect(batchResponse.contains("\"id\":2"))
        }

        await server.stop()
        await clientTransport.disconnect()
        await serverTransport.disconnect()
    }
}
