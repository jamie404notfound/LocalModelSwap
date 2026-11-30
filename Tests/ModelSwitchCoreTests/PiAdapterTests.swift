import Foundation
import XCTest
@testable import ModelSwitchCore

final class PiAdapterTests: XCTestCase {
    private let modelID = "beamster/GLM-5.3-Flash-Sushi-2.4bpw"
    private var agentDir: URL!

    override func setUpWithError() throws {
        agentDir = try makeTempDir("pi")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: agentDir)
        super.tearDown()
    }

    private func adapter() -> PiAdapter {
        PiAdapter(paths: PiPaths(agentDir: agentDir))
    }

    private func request(
        provider: ProviderConfiguration = TestConfig.provider(),
        model: String? = nil,
        context: String = "262144"
    ) -> AgentApplyRequest {
        AgentApplyRequest(
            provider: provider,
            modelID: model ?? modelID,
            contextTokens: context
        )
    }

    // MARK: Fresh writes

    func testFreshApplyCreatesBothFiles() throws {
        let result = try adapter().apply(request())

        XCTAssertEqual(result.target, .pi)
        XCTAssertEqual(result.writtenFiles, [agentDir.appendingPathComponent("models.json"),
                                             agentDir.appendingPathComponent("settings.json")])
        XCTAssertEqual(result.backups.count, 2)
        XCTAssertEqual(result.toolProviderID, "localswap-sushi")

        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        let entry = models["providers"]!["localswap-sushi"]!
        XCTAssertEqual(entry["name"]?.stringValue, "sushi")
        XCTAssertEqual(entry["baseUrl"]?.stringValue, "http://127.0.0.1:12345/v1")
        XCTAssertEqual(entry["api"]?.stringValue, "openai-completions")
        XCTAssertEqual(entry["apiKey"]?.stringValue, "secret-token")
        let rows = entry["models"]!.arrayValues!
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"]?.stringValue, modelID)
        XCTAssertEqual(rows[0]["contextWindow"]?.intValue, 262144)

        let settings = try readJSONFile(at: agentDir.appendingPathComponent("settings.json"))
        XCTAssertEqual(settings["defaultProvider"]?.stringValue, "localswap-sushi")
        XCTAssertEqual(settings["defaultModel"]?.stringValue, modelID)

        // Same pretty-printed + trailing-newline shape as settings.json writes.
        let text = try readTextFile(at: agentDir.appendingPathComponent("models.json"))
        XCTAssertTrue(text.hasSuffix("}\n"))
    }

    func testEmptyContextFallsBackToProviderDefault() throws {
        _ = try adapter().apply(request(context: ""))
        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        let row = models["providers"]!["localswap-sushi"]!["models"]!.arrayValues![0]
        XCTAssertEqual(row["contextWindow"]?.intValue, 262144) // provider default
    }

    func testGarbageRequestContextFallsBackToProviderDefault() throws {
        _ = try adapter().apply(request(context: "abc"))
        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        let row = models["providers"]!["localswap-sushi"]!["models"]!.arrayValues![0]
        XCTAssertEqual(row["contextWindow"]?.intValue, 262144)
    }

    func testNonNumericEverywhereOmitsContextWindow() throws {
        let provider = TestConfig.provider(defaultContextTokens: "128k")
        _ = try adapter().apply(AgentApplyRequest(provider: provider, modelID: modelID, contextTokens: "abc"))
        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        let row = models["providers"]!["localswap-sushi"]!["models"]!.arrayValues![0]
        XCTAssertNil(row["contextWindow"])
    }

    // MARK: Preservation

    func testApplyPreservesUserContentAndOtherProviders() throws {
        let modelsURL = agentDir.appendingPathComponent("models.json")
        let settingsURL = agentDir.appendingPathComponent("settings.json")
        try writeTextFile("""
        {
          "$schema": "https://example.invalid/models.schema.json",
          "providers": {
            "anthropic": { "baseUrl": "https://api.anthropic.com", "oauth": "radius" },
            "localswap-sushi": {
              "headers": { "X-Custom": "keep-me" },
              "models": [
                { "id": "old/model", "contextWindow": 111, "reasoning": true, "maxTokens": 8192 }
              ]
            }
          }
        }
        """, to: modelsURL)
        try writeTextFile("""
        { "theme": "solarized", "packages": ["npm:pi-lens"] }
        """, to: settingsURL)

        _ = try adapter().apply(request())

        let models = try readJSONFile(at: modelsURL)
        XCTAssertEqual(keys(models), ["$schema", "providers"]) // original order kept
        XCTAssertNotNil(models["providers"]!["anthropic"]!["oauth"])
        let entry = models["providers"]!["localswap-sushi"]!
        XCTAssertEqual(entry["headers"]!["X-Custom"]?.stringValue, "keep-me")
        XCTAssertEqual(entry["baseUrl"]?.stringValue, "http://127.0.0.1:12345/v1")

        let rows = entry["models"]!.arrayValues!
        XCTAssertEqual(rows.count, 2)
        let old = rows.first { $0["id"]?.stringValue == "old/model" }!
        XCTAssertEqual(old["contextWindow"]?.intValue, 111) // untouched
        XCTAssertEqual(old["reasoning"]?.boolValue, true)
        XCTAssertEqual(old["maxTokens"]?.intValue, 8192)
        XCTAssertEqual(rows.last?["id"]?.stringValue, modelID)

        let settings = try readJSONFile(at: settingsURL)
        XCTAssertEqual(settings["theme"]?.stringValue, "solarized")
        XCTAssertEqual(settings["packages"]!.arrayValues!.count, 1)
        XCTAssertEqual(settings["defaultModel"]?.stringValue, modelID)
    }

    func testUpdatingExistingModelEntryKeepsUserFields() throws {
        let modelsURL = agentDir.appendingPathComponent("models.json")
        try writeTextFile("""
        { "providers": { "localswap-sushi": {
            "models": [ { "id": "\(modelID)", "contextWindow": 999, "reasoning": true } ]
        } } }
        """, to: modelsURL)

        _ = try adapter().apply(request(context: "131072"))

        let models = try readJSONFile(at: modelsURL)
        let row = models["providers"]!["localswap-sushi"]!["models"]!.arrayValues![0]
        XCTAssertEqual(row["contextWindow"]?.intValue, 131072) // managed field updated
        XCTAssertEqual(row["reasoning"]?.boolValue, true)      // user field kept
    }

    func testSecondSwitchKeepsEarlierModel() throws {
        _ = try adapter().apply(request())
        _ = try adapter().apply(request(model: "beamster/DeepSeek-V4.1", context: "962000"))

        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        let rows = models["providers"]!["localswap-sushi"]!["models"]!.arrayValues!
        XCTAssertEqual(rows.compactMap { $0["id"]?.stringValue }, [modelID, "beamster/DeepSeek-V4.1"])

        let settings = try readJSONFile(at: agentDir.appendingPathComponent("settings.json"))
        XCTAssertEqual(settings["defaultModel"]?.stringValue, "beamster/DeepSeek-V4.1")
    }

    // MARK: Refusals

    func testCommentsInModelsJSONRefusedWithoutWrite() throws {
        let modelsURL = agentDir.appendingPathComponent("models.json")
        let original = """
        // hand-tuned
        { "providers": {} }
        """
        try writeTextFile(original, to: modelsURL)

        do {
            _ = try adapter().apply(request())
            XCTFail("expected refusal")
        } catch APIError.decoding(let message) {
            XCTAssertTrue(message.contains("models.json"))
            XCTAssertTrue(message.contains("not plain JSON"))
        }
        XCTAssertEqual(try readTextFile(at: modelsURL), original)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: agentDir.appendingPathComponent("settings.json").path)
        )
    }

    func testBrokenSettingsJSONNamesSettingsFileAfterModelsWritten() throws {
        // models.json is fine, so it lands first; settings.json has comments
        // and must be the file the error names (proven by the backup count).
        let settingsURL = agentDir.appendingPathComponent("settings.json")
        let broken = """
        { // themed
          "theme": "dark"
        }
        """
        try writeTextFile(broken, to: settingsURL)

        do {
            _ = try adapter().apply(request())
            XCTFail("expected refusal")
        } catch APIError.decoding(let message) {
            XCTAssertTrue(message.contains("settings.json"))
            XCTAssertTrue(message.contains("not plain JSON"))
        }
        let models = try readJSONFile(at: agentDir.appendingPathComponent("models.json"))
        XCTAssertNotNil(models["providers"]?["localswap-sushi"])
        XCTAssertEqual(try readTextFile(at: settingsURL), broken)
    }

    // MARK: Snapshot / install

    func testSnapshotAfterApply() throws {
        _ = try adapter().apply(request())
        let snapshot = adapter().snapshot()
        XCTAssertEqual(snapshot?.providerID, "localswap-sushi")
        XCTAssertEqual(snapshot?.model, modelID)
        XCTAssertEqual(snapshot?.baseURL, "http://127.0.0.1:12345/v1")
    }

    func testSnapshotNilWhenNothingConfigured() throws {
        XCTAssertNil(adapter().snapshot())
    }

    func testIsInstalledFalseWithoutAgentDir() {
        let missing = URL(fileURLWithPath: agentDir.path).appendingPathComponent("nope")
        XCTAssertFalse(PiAdapter(paths: PiPaths(agentDir: missing)).isInstalled())
    }

    // MARK: Slug + file plumbing

    func testProviderIDSlug() {
        XCTAssertEqual(AgentProviderID.id(for: TestConfig.provider()), "localswap-sushi")
        XCTAssertEqual(
            AgentProviderID.id(for: TestConfig.provider(name: "My Studio!! 50")),
            "localswap-my-studio-50"
        )
        XCTAssertEqual(
            AgentProviderID.id(for: TestConfig.provider(name: "___")),
            "localswap-provider"
        )
    }

    func testBackupsLandInPiBackupsDir() throws {
        let result = try adapter().apply(request())
        let names = try FileManager.default.contentsOfDirectory(atPath: agentDir.appendingPathComponent("backups").path)
        XCTAssertEqual(Set(names), Set(result.backups.map(\.lastPathComponent)))
        XCTAssertTrue(names.contains { $0.hasPrefix("models.json.") })
        XCTAssertTrue(names.contains { $0.hasPrefix("settings.json.") })
    }
}
