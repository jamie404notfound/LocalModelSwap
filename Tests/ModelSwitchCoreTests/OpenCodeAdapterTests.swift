import Foundation
import XCTest
@testable import ModelSwitchCore

final class OpenCodeAdapterTests: XCTestCase {
    private let modelID = "beamster/GLM-5.3-Flash-Sushi-2.4bpw"
    private var configDir: URL!

    override func setUpWithError() throws {
        configDir = try makeTempDir("opencode")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: configDir)
        super.tearDown()
    }

    private func adapter(configURL: URL? = nil) -> OpenCodeAdapter {
        OpenCodeAdapter(paths: OpenCodePaths(configDir: configDir, configURL: configURL))
    }

    private func request(
        provider: ProviderConfiguration = TestConfig.provider(),
        context: String = "262144"
    ) -> AgentApplyRequest {
        AgentApplyRequest(provider: provider, modelID: modelID, contextTokens: context)
    }

    // MARK: Fresh write

    func testFreshApplyCreatesPlainJSON() throws {
        let result = try adapter().apply(request())
        let url = configDir.appendingPathComponent("opencode.json")
        XCTAssertEqual(result.writtenFiles, [url])
        XCTAssertEqual(result.toolProviderID, "localswap-sushi")

        let root = try readJSONFile(at: url)
        XCTAssertEqual(root["$schema"]?.stringValue, "https://opencode.ai/config.json")
        let entry = root["providers"]!["localswap-sushi"]!
        XCTAssertEqual(entry["name"]?.stringValue, "sushi")
        XCTAssertEqual(entry["package"]?.stringValue, "@opencode/ai/providers/openai-compatible")
        XCTAssertEqual(entry["settings"]!["baseURL"]?.stringValue, "http://127.0.0.1:12345/v1")
        XCTAssertEqual(entry["settings"]!["apiKey"]?.stringValue, "secret-token")
        let modelEntry = entry["models"]![modelID]!
        XCTAssertEqual(modelEntry["limit"]!["context"]?.intValue, 262144)
        XCTAssertEqual(root["model"]?.stringValue, "localswap-sushi/\(modelID)")
        XCTAssertEqual(result.backups.count, 1)
    }

    func testJSONCFileUsedWhenOnlyVariantPresent() throws {
        let jsonc = configDir.appendingPathComponent("opencode.jsonc")
        try writeTextFile("{ \"theme\": \"matrix\" }", to: jsonc)

        _ = try adapter().apply(request())

        XCTAssertTrue(FileManager.default.fileExists(atPath: jsonc.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: configDir.appendingPathComponent("opencode.json").path)
        )
        let root = try readJSONFile(at: jsonc)
        XCTAssertEqual(root["theme"]?.stringValue, "matrix")
        XCTAssertEqual(root["model"]?.stringValue, "localswap-sushi/\(modelID)")
    }

    // MARK: Preservation + upsert semantics

    func testPreservesOtherProvidersAndModelFields() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("""
        {
          "$schema": "https://opencode.ai/config.json",
          "theme": "matrix",
          "provider": { "legacy": { "npm": "@ai-sdk/openai-compatible", "options": { "baseURL": "http://old/v1" } } },
          "providers": {
            "custom": { "package": "@opencode/ai/providers/anthropic-compatible", "models": {} },
            "localswap-sushi": {
              "env": ["KEEP_ME"],
              "models": { "old/model": { "name": "Old" } }
            }
          },
          "model": "old/thing"
        }
        """, to: url)

        _ = try adapter().apply(request())

        let root = try readJSONFile(at: url)
        XCTAssertEqual(root["theme"]?.stringValue, "matrix")
        XCTAssertNotNil(root["provider"]!["legacy"]!["npm"])
        XCTAssertNotNil(root["providers"]!["custom"])
        let entry = root["providers"]!["localswap-sushi"]!
        XCTAssertEqual(entry["env"]!.arrayValues!.count, 1)
        XCTAssertNotNil(entry["models"]!["old/model"])
        XCTAssertEqual(root["model"]?.stringValue, "localswap-sushi/\(modelID)")
    }

    func testLimitMergeKeepsOutputAndUpdatesContext() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("""
        { "providers": { "localswap-sushi": {
            "models": { "\(modelID)": { "name": "Kept", "limit": { "context": 1, "output": 4096 } } }
        } } }
        """, to: url)

        _ = try adapter().apply(request(context: "131072"))

        let root = try readJSONFile(at: url)
        let modelEntry = root["providers"]!["localswap-sushi"]!["models"]![modelID]!
        XCTAssertEqual(modelEntry["name"]?.stringValue, "Kept")
        XCTAssertEqual(modelEntry["limit"]!["context"]?.intValue, 131072)
        XCTAssertEqual(modelEntry["limit"]!["output"]?.intValue, 4096)
    }

    func testBaseURLDoesNotDoubleV1() throws {
        let provider = TestConfig.provider(baseURL: "http://127.0.0.1:12345/v1")
        _ = try adapter().apply(AgentApplyRequest(provider: provider, modelID: modelID))

        let root = try readJSONFile(at: configDir.appendingPathComponent("opencode.json"))
        XCTAssertEqual(root["providers"]!["localswap-sushi"]!["settings"]!["baseURL"]?.stringValue,
                       "http://127.0.0.1:12345/v1")
    }

    // MARK: Refusals

    func testCommentsRefusedWithoutWrite() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        let original = """
        {
          // pinned by hand
          "model": "anthropic/claude"
        }
        """
        try writeTextFile(original, to: url)

        do {
            _ = try adapter().apply(request())
            XCTFail("expected refusal")
        } catch APIError.decoding(let message) {
            XCTAssertTrue(message.contains("opencode.json"))
            XCTAssertTrue(message.contains("not plain JSON"))
        }
        XCTAssertEqual(try readTextFile(at: url), original)
    }

    func testNonObjectRootRefused() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("[1,2]", to: url)
        do {
            _ = try adapter().apply(request())
            XCTFail("expected refusal")
        } catch APIError.decoding(let message) {
            XCTAssertTrue(message.contains("JSON object"))
        }
    }

    // MARK: Snapshot

    func testSnapshotStringReferenceStripsV1() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("""
        { "providers": { "localswap-sushi": {
            "settings": { "baseURL": "http://127.0.0.1:12345/v1" }
        } }, "model": "localswap-sushi/\(modelID)" }
        """, to: url)

        let snapshot = adapter().snapshot()
        XCTAssertEqual(snapshot?.baseURL, "http://127.0.0.1:12345")
        XCTAssertEqual(snapshot?.model, modelID)
        XCTAssertEqual(snapshot?.providerID, "localswap-sushi")
    }

    func testSnapshotObjectReferenceAndLegacyOptions() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("""
        {
          "provider": { "localswap-omlx": { "options": { "baseURL": "http://127.0.0.1:4200/v1" } } },
          "model": { "providerID": "localswap-omlx", "model": "some/model" }
        }
        """, to: url)

        let snapshot = adapter().snapshot()
        XCTAssertEqual(snapshot?.baseURL, "http://127.0.0.1:4200")
        XCTAssertEqual(snapshot?.model, "some/model")
    }

    func testSnapshotNilWithoutModelKey() throws {
        let url = configDir.appendingPathComponent("opencode.json")
        try writeTextFile("{ \"theme\": \"matrix\" }", to: url)
        XCTAssertNil(adapter().snapshot())
    }

    func testIsInstalledFalseWithoutConfigDir() {
        let missing = configDir.appendingPathComponent("absent")
        XCTAssertFalse(OpenCodeAdapter(paths: OpenCodePaths(configDir: missing)).isInstalled())
    }
}
