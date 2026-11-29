import Foundation
import XCTest
@testable import ModelSwitchCore

final class ClaudeCodeAdapterTests: XCTestCase {
    private var temp: TempClaudeDir!

    override func setUpWithError() throws {
        temp = try TempClaudeDir()
    }

    override func tearDown() {
        temp?.remove()
        super.tearDown()
    }

    private func adapter() -> ClaudeCodeAdapter {
        ClaudeCodeAdapter(paths: temp.paths)
    }

    func testApplyWritesEnvBlockAndPreservesForeignKeys() throws {
        let provider = TestConfig.provider()
        try temp.writeSettings(.makeObject([
            ("theme", .string("dark")),
            ("env", .makeObject([("EXISTING", .string("keep"))])),
            ("permissions", .makeObject([("allow", .array([.string("Bash")]))])),
        ]))

        let result = try adapter().apply(
            AgentApplyRequest(provider: provider, modelID: "some/model", contextTokens: "131072")
        )

        XCTAssertEqual(result.target, .claude)
        XCTAssertEqual(result.writtenFiles, [temp.paths.settingsURL])
        XCTAssertEqual(result.backups.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.backups[0].path))
        XCTAssertTrue(result.backups[0].lastPathComponent.hasPrefix("settings.json."))

        let settings = try readJSONFile(at: temp.paths.settingsURL)
        // ProviderApplier always appends its modelSettings map after the env.
        XCTAssertEqual(keys(settings), ["theme", "env", "permissions", "modelSettings"])
        let env = settings["env"]!
        XCTAssertEqual(env["ANTHROPIC_BASE_URL"]?.stringValue, "http://127.0.0.1:12345")
        XCTAssertEqual(env["ANTHROPIC_MODEL"]?.stringValue, "some/model")
        XCTAssertEqual(env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"]?.stringValue, "131072")
        XCTAssertEqual(env["EXISTING"]?.stringValue, "keep")

        let backupText = try readTextFile(at: result.backups[0])
        XCTAssertTrue(backupText.contains("\"EXISTING\""))
    }

    func testSnapshotMapsClaudeSnapshot() throws {
        let provider = TestConfig.provider()
        try temp.writeSettings(.makeObject([
            ("env", SettingsMapping.environment(provider: provider, model: "some/model")),
        ]))
        let snapshot = adapter().snapshot()
        XCTAssertEqual(snapshot?.baseURL, "http://127.0.0.1:12345")
        XCTAssertEqual(snapshot?.model, "some/model")
        XCTAssertNil(snapshot?.providerID)
    }

    func testSnapshotNilForMissingOrEmptySettings() throws {
        XCTAssertNil(adapter().snapshot())
        try temp.writeSettings(.object([]))
        XCTAssertNil(adapter().snapshot())
    }

    func testIsInstalledFollowsClaudeDir() {
        XCTAssertTrue(adapter().isInstalled())
        let missing = AppPaths(
            claudeDir: temp.url.appendingPathComponent("absent"),
            appConfigURL: temp.paths.appConfigURL
        )
        XCTAssertFalse(ClaudeCodeAdapter(paths: missing).isInstalled())
    }
}
