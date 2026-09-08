import Foundation
import Testing

@testable import MCP

@Suite("Logging Tests")
struct LoggingTests {
    // MARK: - LogLevel Tests

    @Test("LogLevel case values")
    func testLogLevelCases() throws {
        #expect(LogLevel.debug.rawValue == "debug")
        #expect(LogLevel.info.rawValue == "info")
        #expect(LogLevel.notice.rawValue == "notice")
        #expect(LogLevel.warning.rawValue == "warning")
        #expect(LogLevel.error.rawValue == "error")
        #expect(LogLevel.critical.rawValue == "critical")
        #expect(LogLevel.alert.rawValue == "alert")
        #expect(LogLevel.emergency.rawValue == "emergency")
    }

    @Test("LogLevel encoding and decoding")
    func testLogLevelEncodingDecoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for level in LogLevel.allCases {
            let data = try encoder.encode(level)
            let decoded = try decoder.decode(LogLevel.self, from: data)
            #expect(decoded == level)

            // Verify it encodes to the raw string value
            let jsonString = String(data: data, encoding: .utf8)
            #expect(jsonString == "\"\(level.rawValue)\"")
        }
    }

    // MARK: - Log level selection
    //
    // The `logging/setLevel` request tests that used to live here are DELETED, not
    // adapted: the request no longer exists. The level is now named per-request in
    // `_meta["io.modelcontextprotocol/logLevel"]`, and — the part worth testing — its
    // ABSENCE means the server MUST NOT send log notifications for that request at
    // all. A renamed setLevel test would have asserted nothing about that rule.

    @Test("A request that names no log level opts out of log notifications entirely")
    func testAbsentLogLevelMeansSilence() throws {
        let silent = RequestMeta(protocolVersion: Version.current)
        #expect(silent.logLevel == nil)

        // Round-trip through the wire shape, because the rule is about what is on the
        // wire: a `_meta` with no logLevel key, not a Swift `nil` that encodes as one.
        guard case .object(let meta) = silent.asMetaObject else {
            #expect(Bool(false), "asMetaObject must be an object")
            return
        }
        #expect(meta[MCP20.MetaKey.logLevel] == nil)
        #expect(meta[MCP20.MetaKey.protocolVersion] == .string(Version.current))
    }

    @Test("A named log level travels in _meta and parses back")
    func testLogLevelRoundTripsThroughMeta() throws {
        var asking = RequestMeta(protocolVersion: Version.current)
        asking.logLevel = .warning

        guard case .object(let meta) = asking.asMetaObject,
            case .string(let level) = meta[MCP20.MetaKey.logLevel]
        else {
            #expect(Bool(false), "logLevel must be encoded into _meta")
            return
        }
        #expect(level == "warning")

        let params = Value.object(["_meta": asking.asMetaObject])
        let parsed = try RequestMeta.validating(
            params: params, headerVersion: Version.current
        ).get()
        #expect(parsed.logLevel == .warning)
    }

    // MARK: - LogMessageNotification Tests

    @Test("LogMessageNotification initialization")
    func testLogMessageNotificationInitialization() throws {
        let data = Value.object([
            "message": Value.string("Test log message"),
            "code": Value.int(42)
        ])

        let params = LogMessageNotification.Parameters(
            level: .info,
            logger: "test-logger",
            data: data
        )

        #expect(params.level == LogLevel.info)
        #expect(params.logger == "test-logger")
        #expect(params.data == data)
    }

    @Test("LogMessageNotification with nil logger")
    func testLogMessageNotificationWithNilLogger() throws {
        let data = Value.object(["message": Value.string("Test")])

        let params = LogMessageNotification.Parameters(
            level: .debug,
            logger: nil,
            data: data
        )

        #expect(params.level == LogLevel.debug)
        #expect(params.logger == nil)
        #expect(params.data == data)
    }

    @Test("LogMessageNotification encoding")
    func testLogMessageNotificationEncoding() throws {
        let data = Value.object([
            "error": Value.string("Connection failed"),
            "details": .object([
                "host": Value.string("localhost"),
                "port": Value.int(5432)
            ])
        ])

        let notification = LogMessageNotification.message(
            .init(level: .error, logger: "database", data: data)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let encodedData = try encoder.encode(notification)
        let json = try JSONSerialization.jsonObject(with: encodedData) as? [String: Any]

        guard let jsonValue = json else {
            Issue.record("Failed to parse JSON")
            return
        }

        #expect(jsonValue["jsonrpc"] as? String == "2.0")
        #expect(jsonValue["method"] as? String == "notifications/message")

        guard let params = jsonValue["params"] as? [String: Any] else {
            Issue.record("Failed to get params")
            return
        }
        #expect(params["level"] as? String == "error")
        #expect(params["logger"] as? String == "database")

        guard let dataDict = params["data"] as? [String: Any] else {
            Issue.record("Failed to get data")
            return
        }
        #expect(dataDict["error"] as? String == "Connection failed")
    }

    @Test("LogMessageNotification decoding")
    func testLogMessageNotificationDecoding() throws {
        let json = """
        {
            "jsonrpc": "2.0",
            "method": "notifications/message",
            "params": {
                "level": "info",
                "logger": "app",
                "data": {
                    "message": "Server started",
                    "port": 8080
                }
            }
        }
        """

        let decoder = JSONDecoder()
        let notification = try decoder.decode(Message<LogMessageNotification>.self, from: json.data(using: .utf8)!)

        #expect(notification.method == "notifications/message")
        #expect(notification.params.level == LogLevel.info)
        #expect(notification.params.logger == "app")

        if case .object(let dataDict) = notification.params.data {
            #expect(dataDict["message"] == Value.string("Server started"))
            #expect(dataDict["port"] == Value.int(8080))
        } else {
            Issue.record("Expected object data")
        }
    }

    // MARK: - Client Integration Tests

    /// Retitled and re-pointed: `setLoggingLevel` no longer SENDS anything.
    ///
    /// `logging/setLevel` was removed. The level now travels per-request in
    /// `_meta["io.modelcontextprotocol/logLevel"]`, so the observable effect is on the
    /// NEXT request's body — not on a server handler, and not on the wire at the moment
    /// it is called. Asserting a server handler ran would be asserting a request that
    /// no longer exists.
    @Test("setLoggingLevel stamps the level onto every subsequent request")
    func testClientLogLevelStampedOnRequests() async throws {
        let transport = MockTransport()
        let client = Client(name: "TestClient", version: "1.0")

        // Answer the discovery `connect` performs, so the client reaches a usable state.
        let discoverTask = Task {
            try await Task.sleep(for: .milliseconds(10))
            if let last = await transport.sentMessages.last,
                let data = last.data(using: .utf8),
                let request = try? JSONDecoder().decode(Request<Discover>.self, from: data)
            {
                try await transport.queue(
                    response: Discover.response(
                        id: request.id, result: .init(capabilities: .init(logging: .init()))))
            }
        }
        _ = try await client.connect(transport: transport)
        discoverTask.cancel()

        await client.setLoggingLevel(.warning)

        // Fire any request and read what actually went out.
        _ = try await client.send(Discover.request(.init()))
        try await Task.sleep(for: .milliseconds(50))

        let sent = await transport.sentMessages.last
        let json =
            try JSONSerialization.jsonObject(with: Data((sent ?? "").utf8)) as? [String: Any]
        let meta = (json?["params"] as? [String: Any])?["_meta"] as? [String: Any]
        #expect(meta?["io.modelcontextprotocol/logLevel"] as? String == "warning")

        // Clearing it must REMOVE the key, not send an empty one: absence is what tells
        // the server to send no log notifications at all.
        await client.setLoggingLevel(nil)
        _ = try await client.send(Discover.request(.init()))
        try await Task.sleep(for: .milliseconds(50))
        let after = await transport.sentMessages.last
        let afterJSON =
            try JSONSerialization.jsonObject(with: Data((after ?? "").utf8)) as? [String: Any]
        let afterMeta = (afterJSON?["params"] as? [String: Any])?["_meta"] as? [String: Any]
        #expect(afterMeta?["io.modelcontextprotocol/logLevel"] == nil)

        await client.disconnect()
    }

    // MARK: - Server Integration Tests

    @Test("Server log method sends notification")
    func testServerLogMethod() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0")
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(logging: .init())
        )

        actor TestState {
            var logMessages: [(level: LogLevel, logger: String?, data: Value)] = []
            func addLog(level: LogLevel, logger: String?, data: Value) {
                logMessages.append((level, logger, data))
            }
            func getLogs() -> [(level: LogLevel, logger: String?, data: Value)] { logMessages }
        }

        let state = TestState()

        // Register handler for log notifications on client
        await client.onNotification(LogMessageNotification.self) { message in
            await state.addLog(
                level: message.params.level,
                logger: message.params.logger,
                data: message.params.data
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Send a log message
        let logData = Value.object([
            "message": Value.string("Test log"),
            "count": Value.int(42)
        ])

        try await server.log(level: .info, logger: "test", data: logData)

        // Wait for message processing
        try await Task.sleep(for: .milliseconds(100))

        // Verify the notification was received
        let logs = await state.getLogs()
        #expect(logs.count == 1)
        #expect(logs[0].level == LogLevel.info)
        #expect(logs[0].logger == "test")
        #expect(logs[0].data == logData)

        await client.disconnect()
        await server.stop()
    }

    @Test("Server log method with codable data")
    func testServerLogMethodWithCodableData() async throws {
        struct LogData: Codable, Hashable {
            let message: String
            let timestamp: String
            let code: Int
        }

        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0")
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(logging: .init())
        )

        actor TestState {
            var logMessages: [(level: LogLevel, logger: String?, data: Value)] = []
            func addLog(level: LogLevel, logger: String?, data: Value) {
                logMessages.append((level, logger, data))
            }
            func getLogs() -> [(level: LogLevel, logger: String?, data: Value)] { logMessages }
        }

        let state = TestState()

        // Register handler for log notifications on client
        await client.onNotification(LogMessageNotification.self) { message in
            await state.addLog(
                level: message.params.level,
                logger: message.params.logger,
                data: message.params.data
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Send a log message with codable data
        let logData = LogData(
            message: "Error occurred",
            timestamp: "2025-01-29T12:00:00Z",
            code: 500
        )

        try await server.log(level: .error, logger: "api", data: logData)

        // Wait for message processing
        try await Task.sleep(for: .milliseconds(100))

        // Verify the notification was received
        let logs = await state.getLogs()
        #expect(logs.count == 1)
        #expect(logs[0].level == LogLevel.error)
        #expect(logs[0].logger == "api")

        // Verify data content
        if case .object(let dataDict) = logs[0].data {
            #expect(dataDict["message"] == Value.string("Error occurred"))
            #expect(dataDict["timestamp"] == Value.string("2025-01-29T12:00:00Z"))
            #expect(dataDict["code"] == Value.int(500))
        } else {
            Issue.record("Expected object data")
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("Server log without logger name")
    func testServerLogWithoutLoggerName() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0")
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(logging: .init())
        )

        actor TestState {
            var logMessages: [(level: LogLevel, logger: String?, data: Value)] = []
            func addLog(level: LogLevel, logger: String?, data: Value) {
                logMessages.append((level, logger, data))
            }
            func getLogs() -> [(level: LogLevel, logger: String?, data: Value)] { logMessages }
        }

        let state = TestState()

        // Register handler for log notifications on client
        await client.onNotification(LogMessageNotification.self) { message in
            await state.addLog(
                level: message.params.level,
                logger: message.params.logger,
                data: message.params.data
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Send a log message without logger name
        let logData = Value.object(["message": Value.string("Generic log")])
        try await server.log(level: .debug, data: logData)

        // Wait for message processing
        try await Task.sleep(for: .milliseconds(100))

        // Verify the notification was received
        let logs = await state.getLogs()
        #expect(logs.count == 1)
        #expect(logs[0].level == LogLevel.debug)
        #expect(logs[0].logger == nil)

        await client.disconnect()
        await server.stop()
    }

    @Test("Multiple log levels sent correctly")
    func testMultipleLogLevels() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()

        let client = Client(name: "TestClient", version: "1.0")
        let server = Server(
            name: "TestServer",
            version: "1.0",
            capabilities: .init(logging: .init())
        )

        actor TestState {
            var logMessages: [(level: LogLevel, logger: String?, data: Value)] = []
            func addLog(level: LogLevel, logger: String?, data: Value) {
                logMessages.append((level, logger, data))
            }
            func getLogs() -> [(level: LogLevel, logger: String?, data: Value)] { logMessages }
        }

        let state = TestState()

        // Register handler for log notifications on client
        await client.onNotification(LogMessageNotification.self) { message in
            await state.addLog(
                level: message.params.level,
                logger: message.params.logger,
                data: message.params.data
            )
        }

        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        // Send log messages at different levels
        try await server.log(level: .debug, data: Value.object(["msg": Value.string("Debug message")]))
        try await server.log(level: .info, data: Value.object(["msg": Value.string("Info message")]))
        try await server.log(level: .warning, data: Value.object(["msg": Value.string("Warning message")]))
        try await server.log(level: .error, data: Value.object(["msg": Value.string("Error message")]))
        try await server.log(level: .critical, data: Value.object(["msg": Value.string("Critical message")]))

        // Wait for message processing
        try await Task.sleep(for: .milliseconds(200))

        // Verify all notifications were received
        let logs = await state.getLogs()
        #expect(logs.count == 5)
        #expect(logs[0].level == LogLevel.debug)
        #expect(logs[1].level == LogLevel.info)
        #expect(logs[2].level == LogLevel.warning)
        #expect(logs[3].level == LogLevel.error)
        #expect(logs[4].level == LogLevel.critical)

        await client.disconnect()
        await server.stop()
    }
}
