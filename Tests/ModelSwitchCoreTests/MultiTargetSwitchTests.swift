import Foundation
import XCTest
@testable import ModelSwitchCore

/// Stage 2: multi-target `.writingSettings` phase + config schema v2 migration.
@MainActor
final class MultiTargetSwitchTests: XCTestCase {
    private var dir: TempClaudeDir!
    private var piDir: URL!
    private var openCodeDir: URL!

    override func setUpWithError() throws {
        dir = try TempClaudeDir()
        piDir = try makeTempDir("pi-engine")
        openCodeDir = try makeTempDir("opencode-engine")
    }

    override func tearDown() {
        dir?.remove()
        try? FileManager.default.removeItem(at: piDir)
        try? FileManager.default.removeItem(at: openCodeDir)
        super.tearDown()
    }

    private func allTargets() -> [AgentTarget: AgentTargetSettings] {
        var targets = AgentTargetSettings.defaults
        targets[.pi] = AgentTargetSettings(enabled: true, agentDir: piDir.path)
        targets[.opencode] = AgentTargetSettings(
            enabled: true,
            configURL: openCodeDir.appendingPathComponent("opencode.json").path
        )
        return targets
    }

    private func makeRequest(
        targets: [AgentTarget: AgentTargetSettings]
    ) -> (SwitchRequest, FakeServerAPI) {
        let provider = TestConfig.provider(modelOverrides: ["C": "962000"])
        let api = FakeServerAPI(models: [
            ServerModel(id: "A", loaded: true, state: .ready),
            ServerModel(id: "C", loaded: false, state: .unloaded),
        ])
        let server = TestConfig.server(provider: provider, api: api)
        let request = SwitchRequest(
            server: server,
            modelID: "C",
            options: SwitchOptions(
                pollInterval: .milliseconds(20),
                unloadTimeout: .seconds(2),
                loadTimeout: .seconds(5),
                verifyTimeout: .seconds(2)
            ),
            paths: dir.paths,
            targets: targets
        )
        return (request, api)
    }

    // MARK: Engine multi-write

    func testSwitchWritesAllEnabledTargetsInFixedOrder() async throws {
        let (request, _) = makeRequest(targets: allTargets())
        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .success(let success) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(success.results.map(\.target), [.claude, .pi, .opencode])
        XCTAssertNotNil(success.results.first { $0.target == .claude }?.backups.first)

        let settings = try readJSONFile(at: dir.paths.settingsURL)
        XCTAssertEqual(settings["env"]?["ANTHROPIC_MODEL"]?.stringValue, "C")

        let piModels = try readJSONFile(at: piDir.appendingPathComponent("models.json"))
        let row = piModels["providers"]!["localswap-sushi"]!["models"]!.arrayValues![0]
        XCTAssertEqual(row["id"]?.stringValue, "C")
        XCTAssertEqual(row["contextWindow"]?.intValue, 962000)
        let piSettings = try readJSONFile(at: piDir.appendingPathComponent("settings.json"))
        XCTAssertEqual(piSettings["defaultProvider"]?.stringValue, "localswap-sushi")
        XCTAssertEqual(piSettings["defaultModel"]?.stringValue, "C")

        let openCode = try readJSONFile(at: openCodeDir.appendingPathComponent("opencode.json"))
        XCTAssertEqual(openCode["model"]?.stringValue, "localswap-sushi/C")
        let limit = openCode["providers"]!["localswap-sushi"]!["models"]!["C"]!["limit"]!
        XCTAssertEqual(limit["context"]?.intValue, 962000)
    }

    func testWritingSettingsEmitsOneStepPerEnabledTarget() async throws {
        let (request, _) = makeRequest(targets: allTargets())
        var steps: [SwitchStep] = []
        _ = await SwitchEngine().run(request) { step in
            steps.append(step)
        }
        let writes = steps.filter { $0.phase == .writingSettings }
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(
            writes.compactMap(\.detail),
            ["updating Claude Code", "updating Pi", "updating OpenCode"]
        )
    }

    func testPartialFailureKeepsEarlierWritesAndNamesFiles() async throws {
        var targets = allTargets()
        try writeTextFile("// hand tuned\n{ \"providers\": {} }", to: piDir.appendingPathComponent("models.json"))
        let (request, _) = makeRequest(targets: targets)

        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .failed(let failure) = outcome else {
            return XCTFail("expected failure, got \(outcome)")
        }
        XCTAssertTrue(failure.message.contains("Pi"))
        XCTAssertTrue(failure.message.contains("not plain JSON"))
        XCTAssertTrue(failure.message.contains("already written"))
        // Claude wrote first, OpenCode is attempted after the Pi refusal.
        XCTAssertEqual(failure.results.map(\.target), [.claude, .opencode])
        XCTAssertNotNil(failure.backup)

        let settings = try readJSONFile(at: dir.paths.settingsURL)
        XCTAssertEqual(settings["env"]?["ANTHROPIC_MODEL"]?.stringValue, "C")
        XCTAssertTrue(
            try readTextFile(at: piDir.appendingPathComponent("models.json")).hasPrefix("//")
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: piDir.appendingPathComponent("settings.json").path)
        )
    }

    func testDisabledTargetFilesAreNeverTouched() async throws {
        var targets = allTargets()
        targets[.pi]?.enabled = false
        targets[.opencode]?.enabled = false
        let (request, _) = makeRequest(targets: targets)

        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .success(let success) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(success.results.map(\.target), [.claude])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: piDir.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: openCodeDir.path), [])
    }

    func testDefaultRequestWritesClaudeOnly() async throws {
        let provider = TestConfig.provider(modelOverrides: ["C": "962000"])
        let api = FakeServerAPI(models: [
            ServerModel(id: "A", loaded: true, state: .ready),
            ServerModel(id: "C", loaded: false, state: .unloaded),
        ])
        let request = SwitchRequest(
            server: TestConfig.server(provider: provider, api: api),
            modelID: "C",
            options: SwitchOptions(pollInterval: .milliseconds(20)),
            paths: dir.paths
        )
        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .success(let success) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(success.results.map(\.target), [.claude])
    }
}

// MARK: - Config schema v2

final class ModelSwitchConfigV2Tests: XCTestCase {
    private var dir: TempClaudeDir!

    override func setUpWithError() throws {
        dir = try TempClaudeDir()
    }

    override func tearDown() {
        dir?.remove()
        super.tearDown()
    }

    func testV1FileMigratesToClaudeOnlyDefaults() throws {
        let url = dir.paths.appConfigURL
        try writeTextFile(#"{ "version": 1, "providers": [] }"#, to: url)

        let config = try ModelSwitchConfig.load(from: url)
        XCTAssertEqual(config.version, 1) // file's own value kept until next save
        XCTAssertEqual(config.targets, AgentTargetSettings.defaults)
        XCTAssertEqual(config.enabledTargets, [.claude])

        try config.save()
        let raw = try readJSONFile(at: url)
        XCTAssertEqual(raw["version"]?.intValue, 2)
        XCTAssertEqual(raw["targets"]!["claude"]?["enabled"]?.boolValue, true)
        XCTAssertEqual(raw["targets"]!["pi"]?["enabled"]?.boolValue, false)
        XCTAssertNil(raw["targets"]!["pi"]?["agentDir"]) // nil overrides omitted
    }

    func testTargetsRoundTripAndUnknownKeysIgnored() throws {
        let url = dir.paths.appConfigURL
        try writeTextFile("""
        { "version": 2, "providers": [],
          "targets": {
            "pi": { "enabled": true, "agentDir": "~/pi-alt" },
            "opencode": { "enabled": false, "configURL": "~/oc/opencode.json" },
            "future-tool": { "enabled": true }
          } }
        """, to: url)

        let config = try ModelSwitchConfig.load(from: url)
        // claude absent → enabled default; unknown future-tool ignored.
        XCTAssertEqual(config.enabledTargets, [.claude, .pi])
        XCTAssertEqual(config.targets[.pi]?.agentDir, "~/pi-alt")
        XCTAssertEqual(config.targets[.opencode]?.enabled, false)

        try config.save()
        let reloaded = try ModelSwitchConfig.load(from: url)
        XCTAssertEqual(reloaded, config)
    }

    func testTildeExpansionForOverrides() {
        let settings = AgentTargetSettings(enabled: true, agentDir: "~/custom/pi")
        XCTAssertEqual(
            settings.agentDirURL,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("custom/pi")
        )
        XCTAssertNil(AgentTargetSettings(enabled: true, agentDir: "   ").agentDirURL)
        XCTAssertNil(AgentTargetSettings(enabled: true).configURLValue)
    }

    func testFixtureMakeConfigCarriesFixtureTargets() {
        let support = URL(fileURLWithPath: "/fixture-root", isDirectory: true)
        let config = Fixtures.makeConfig(targets: Fixtures.fixtureTargets(support: support))
        XCTAssertEqual(config.enabledTargets, [.claude, .pi, .opencode])
        XCTAssertEqual(config.targets[.pi]?.agentDir, "/fixture-root/pi-agent")

        // Default stays Claude-only for non-fixture callers.
        XCTAssertEqual(Fixtures.makeConfig().enabledTargets, [.claude])
    }

    func testFixtureTargetsEnableAllThreeInsideFixtureRoot() {
        let support = URL(fileURLWithPath: "/fixture-root", isDirectory: true)
        let targets = Fixtures.fixtureTargets(support: support)
        XCTAssertEqual(targets[.claude]?.enabled, true)
        XCTAssertNil(targets[.claude]?.agentDir)
        XCTAssertEqual(targets[.pi]?.enabled, true)
        XCTAssertEqual(targets[.pi]?.agentDir, "/fixture-root/pi-agent")
        XCTAssertEqual(targets[.opencode]?.enabled, true)
        XCTAssertEqual(targets[.opencode]?.configURL, "/fixture-root/opencode/opencode.json")
    }

    func testWriterFactoryHonorsOverrides() throws {
        let piTemp = try makeTempDir("pi-factory")
        let ocTemp = try makeTempDir("oc-factory")
        defer {
            try? FileManager.default.removeItem(at: piTemp)
            try? FileManager.default.removeItem(at: ocTemp)
        }
        let ocURL = ocTemp.appendingPathComponent("opencode.jsonc")

        let piWriter = AgentTargets.writer(
            for: .pi,
            claudePaths: dir.paths,
            settings: AgentTargetSettings(enabled: true, agentDir: piTemp.path)
        )
        XCTAssertTrue(piWriter is PiAdapter)

        let openCodeWriter = AgentTargets.writer(
            for: .opencode,
            claudePaths: dir.paths,
            settings: AgentTargetSettings(enabled: true, configURL: ocURL.path)
        )
        let adapter = try XCTUnwrap(openCodeWriter as? OpenCodeAdapter)
        XCTAssertEqual(adapter.paths.resolvedConfigURL(), ocURL)
        XCTAssertEqual(
            adapter.paths.backupsDir.path,
            ocTemp.appendingPathComponent("backups").path
        )
    }
}
