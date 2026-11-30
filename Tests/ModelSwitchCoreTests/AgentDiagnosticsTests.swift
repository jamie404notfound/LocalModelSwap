import Foundation
import XCTest
@testable import ModelSwitchCore

final class AgentDiagnosticsTests: XCTestCase {
    private var temp: TempClaudeDir!

    override func setUpWithError() throws {
        temp = try TempClaudeDir()
    }

    override func tearDown() {
        temp?.remove()
        super.tearDown()
    }

    private func piSettings(dir: URL) -> AgentTargetSettings {
        AgentTargetSettings(enabled: true, agentDir: dir.path)
    }

    func testPiWarningWhenModelsJSONIsNotPlainJSON() throws {
        let piDir = try makeTempDir("pi-diag")
        defer { try? FileManager.default.removeItem(at: piDir) }
        try writeTextFile("// tuned\n{ \"providers\": {} }", to: piDir.appendingPathComponent("models.json"))

        let status = AgentDiagnostics.status(for: .pi, claudePaths: temp.paths, settings: piSettings(dir: piDir))
        XCTAssertTrue(status.installed)
        XCTAssertNil(status.snapshot)
        XCTAssertTrue(status.warning?.contains("models.json") == true)
        XCTAssertTrue(status.warning?.contains("not plain JSON") == true)
    }

    func testCleanPiConfigNoWarningAndSnapshot() throws {
        let piDir = try makeTempDir("pi-diag")
        defer { try? FileManager.default.removeItem(at: piDir) }
        _ = try PiAdapter(paths: PiPaths(agentDir: piDir)).apply(
            AgentApplyRequest(provider: TestConfig.provider(), modelID: "m/one", contextTokens: "131072")
        )

        let status = AgentDiagnostics.status(for: .pi, claudePaths: temp.paths, settings: piSettings(dir: piDir))
        XCTAssertNil(status.warning)
        XCTAssertEqual(status.snapshot?.model, "m/one")
        XCTAssertEqual(status.snapshot?.providerID, "localswap-sushi")
    }

    func testClaudeProblemsSurfaceViaSettingsStoreNotHere() throws {
        try writeTextFile("// commented\n{}", to: temp.paths.settingsURL)
        let status = AgentDiagnostics.status(
            for: .claude,
            claudePaths: temp.paths,
            settings: .defaultValue(for: .claude)
        )
        XCTAssertNil(status.warning)
        XCTAssertTrue(status.installed)
    }

    func testPlainJSONCWithoutCommentsIsFine() throws {
        let ocDir = try makeTempDir("oc-diag")
        defer { try? FileManager.default.removeItem(at: ocDir) }
        try writeTextFile(#"{ "model": "anthropic/claude" }"#, to: ocDir.appendingPathComponent("opencode.jsonc"))

        let status = AgentDiagnostics.status(
            for: .opencode,
            claudePaths: temp.paths,
            settings: AgentTargetSettings(
                enabled: true,
                configURL: ocDir.appendingPathComponent("opencode.jsonc").path
            )
        )
        XCTAssertNil(status.warning)
        XCTAssertEqual(status.snapshot?.model, "claude")
    }

    func testMissingTargetNotInstalledNoWarning() throws {
        let missing = temp.url.appendingPathComponent("absent-pi")
        let status = AgentDiagnostics.status(
            for: .pi,
            claudePaths: temp.paths,
            settings: piSettings(dir: missing)
        )
        XCTAssertFalse(status.installed)
        XCTAssertNil(status.snapshot)
        XCTAssertNil(status.warning)
    }

    // MARK: OpenCode legacy collision advisory

    func testOpenCodeLegacyCollisionAdvisory() throws {
        let ocDir = try makeTempDir("oc-legacy")
        defer { try? FileManager.default.removeItem(at: ocDir) }
        try writeTextFile("""
        {
          "provider": { "dup": { "npm": "@ai-sdk/openai-compatible" } },
          "providers": { "dup": { "package": "@opencode/ai/providers/openai-compatible" } },
          "model": "dup/m"
        }
        """, to: ocDir.appendingPathComponent("opencode.json"))

        let status = AgentDiagnostics.status(
            for: .opencode,
            claudePaths: temp.paths,
            settings: AgentTargetSettings(
                enabled: true,
                configURL: ocDir.appendingPathComponent("opencode.json").path
            )
        )
        XCTAssertNil(status.warning)
        XCTAssertTrue(status.advisory?.contains("dup") == true)
        XCTAssertTrue(status.advisory?.contains("legacy") == true)
    }

    func testOpenCodeWithoutOverlapHasNoAdvisory() throws {
        let ocDir = try makeTempDir("oc-clean")
        defer { try? FileManager.default.removeItem(at: ocDir) }
        try writeTextFile(#"{ "providers": { "a": {} }, "model": "a/m" }"#, to: ocDir.appendingPathComponent("opencode.json"))

        let status = AgentDiagnostics.status(
            for: .opencode,
            claudePaths: temp.paths,
            settings: AgentTargetSettings(
                enabled: true,
                configURL: ocDir.appendingPathComponent("opencode.json").path
            )
        )
        XCTAssertNil(status.advisory)
    }

    // MARK: Binary locator

    func testLocatorFindsExecutableOnInjectedPath() throws {
        let binDir = try makeTempDir("locator-bin")
        defer { try? FileManager.default.removeItem(at: binDir) }
        let fake = binDir.appendingPathComponent("pi")
        try writeTextFile("#!/bin/sh\nexit 0\n", to: fake, mode: 0o755)

        let found = AgentToolLocator.findBinary(
            for: .pi,
            environment: ["PATH": binDir.path],
            extraDirs: []
        )
        XCTAssertEqual(found?.path, fake.path)
    }

    func testLocatorIgnoresNonExecutableAndOtherTargets() throws {
        let binDir = try makeTempDir("locator-nonexec")
        defer { try? FileManager.default.removeItem(at: binDir) }
        try writeTextFile("just a file", to: binDir.appendingPathComponent("pi"))

        XCTAssertNil(AgentToolLocator.findBinary(for: .pi, environment: ["PATH": ""], extraDirs: []))
        XCTAssertNil(AgentToolLocator.findBinary(for: .opencode, environment: ["PATH": ""], extraDirs: []))
    }

    func testLocatorNonExecutableFileIsSkipped() throws {
        let binDir = try makeTempDir("locator-mode")
        defer { try? FileManager.default.removeItem(at: binDir) }
        try writeTextFile("not runable", to: binDir.appendingPathComponent("claude"), mode: 0o644)
        XCTAssertNil(AgentToolLocator.findBinary(for: .claude, environment: ["PATH": binDir.path], extraDirs: []))
    }

    func testTargetNotes() {
        XCTAssertEqual(AgentTarget.claude.restartNote, "Restart Claude Code (or open a new session) to apply.")
        XCTAssertTrue(AgentTarget.pi.restartNote.contains("pi"))
        XCTAssertTrue(AgentTarget.opencode.restartNote.contains("opencode"))
        XCTAssertEqual(
            AgentTarget.opencode.scopeNote(toolProviderID: "localswap-sushi"),
            "providers.localswap-sushi entry + top-level model"
        )
        XCTAssertTrue(AgentTarget.claude.scopeNote(toolProviderID: nil).contains("env block"))
    }
}
