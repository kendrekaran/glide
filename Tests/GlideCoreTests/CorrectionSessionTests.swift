import XCTest
@testable import GlideCore

final class CorrectionSessionTests: XCTestCase {
    @MainActor func testHTTPIsOneShotWithSeparateInstructions() async throws {
        let server = StubServer()
        defer { server.unregister() }
        server.enqueueChat(.sse(SSE.reply(["B"])), .sse(SSE.reply(["A"])), .sse(SSE.reply(["B\nopen Mail"])))
        let urlSession = server.makeURLSession()
        var config = ModelPreset.minimax.makeConfig(apiKey: "test", systemPrompt: "AGENT_ONLY")
        config.exampleUser = "AGENT_ONLY"
        config.exampleReply = "AGENT_ONLY"
        let request = try XCTUnwrap(VoiceCorrection(text: "Open fig ma", apple: "Launch FIGMA!", aliases: "fig ma → Figma",
                                                    instructions: "MY_SPELLING", includeApple: false))
        for expected in [request.candidate, request.original, nil] {
            let value = await request.reviewAPI(config, urlSession: urlSession)
            XCTAssertEqual(value, expected)
        }
        XCTAssertEqual(server.chatRequests.count, 3)
        for body in server.chatRequests {
            XCTAssertEqual(body.messages.count, 1)
            XCTAssertTrue(body.bodyText.contains("MY_SPELLING"))
            XCTAssertFalse(body.bodyText.contains("AGENT_ONLY"))
            XCTAssertFalse(body.bodyText.contains("Launch FIGMA!"))
        }
    }

    func testStandaloneOpenCodeSessionsHaveSeparateWorkingDirectories() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("fake-opencode")
        // Report a listening address without opening a socket.
        let script = """
        #!/bin/sh
        pwd >> "$0.paths"
        echo "opencode server listening on http://127.0.0.1:57892"
        exec /bin/sleep 15
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let exited = expectation(description: "servers stopped")
        exited.expectedFulfillmentCount = 2
        var servers = [OpenCodeServerProcess]()
        defer { servers.forEach { $0.stop() } }
        for _ in 0..<2 {
            let server = try await OpenCodeServerProcess.launch(executable: executable.path, agentPrompt: "review",
                                                                 standalone: true) { _ in exited.fulfill() }
            servers.append(server)
        }
        let paths = try String(contentsOf: executable.appendingPathExtension("paths"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(paths).count, 2)
        XCTAssertTrue(servers.allSatisfy(\.isRunning))
        servers.forEach { $0.stop() }
        await fulfillment(of: [exited], timeout: 5)
        for path in paths { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
    }

    @MainActor func testPartialChoiceFromFailedOrTruncatedTurnIsIgnored() async throws {
        let request = try XCTUnwrap(VoiceCorrection(text: "Open fig ma", apple: "Open fig ma", aliases: "fig ma → Figma"))
        var truncated = TurnResult.ok
        truncated.terminalReason = TurnResult.outputLimitReason
        for var result in [TurnResult.interrupted, truncated] {
            result.text = "B"
            let session = MockSession()
            Task { @MainActor [result] in session.push(.result(result)) }
            let decision = await request.reviewOnce(session, timeout: .seconds(1))
            XCTAssertNil(decision)
            XCTAssertEqual(session.sentTexts, [request.input])
        }
    }

    @MainActor func testTimeoutCleansUpAndDiscardsLateReply() async throws {
        let request = try XCTUnwrap(VoiceCorrection(text: "Open fig ma", apple: "Open fig ma", aliases: "fig ma → Figma"))
        let session = MockSession()
        let result = await request.reviewOnce(session, timeout: .milliseconds(15))
        XCTAssertNil(result)
        XCTAssertFalse(session.isRunning)
        XCTAssertNil(session.eventHandler)
        XCTAssertNil(session.sent.first?.image)
        XCTAssertEqual(session.sentTexts, [request.input])
    }
}
