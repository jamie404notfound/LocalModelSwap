import Foundation

/// Locations of Pi's agent config. Mirrors `AppPaths` for one tool:
/// `~/.pi/agent` (override `PI_CODING_AGENT_DIR`), holding `models.json`
/// (providers + model metadata) and `settings.json` (default model lives
/// under `defaultProvider`/`defaultModel`).
public struct PiPaths: Sendable, Equatable {
    public var agentDir: URL

    public init(agentDir: URL) {
        self.agentDir = agentDir
    }

    public static func `default`() -> PiPaths {
        let environment = ProcessInfo.processInfo.environment
        if let custom = environment["PI_CODING_AGENT_DIR"], !custom.isEmpty {
            return PiPaths(agentDir: URL(fileURLWithPath: custom, isDirectory: true))
        }
        return PiPaths(
            agentDir: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".pi/agent", isDirectory: true)
        )
    }

    public var modelsURL: URL {
        agentDir.appendingPathComponent("models.json")
    }

    public var settingsURL: URL {
        agentDir.appendingPathComponent("settings.json")
    }

    public var backupsDir: URL {
        agentDir.appendingPathComponent("backups", isDirectory: true)
    }
}

/// Upserts the `localswap-*` provider block in `~/.pi/agent/models.json` and
/// points Pi's `settings.json` defaults at the switched model. Everything else
/// in both files is preserved; other providers and previously switched models
/// are never deleted.
public struct PiAdapter: AgentConfigWriter {
    public static let api = "openai-completions"

    public let paths: PiPaths

    public init(paths: PiPaths) {
        self.paths = paths
    }

    public var target: AgentTarget { .pi }

    public func isInstalled() -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: paths.agentDir.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    public var configFiles: [URL] { [paths.modelsURL, paths.settingsURL] }

    public func snapshot() -> AgentSnapshot? {
        guard
            let settings = readJSON(paths.settingsURL),
            let providerID = settings["defaultProvider"]?.stringValue,
            let model = settings["defaultModel"]?.stringValue,
            !model.isEmpty
        else { return nil }
        var baseURL = ""
        if
            let models = readJSON(paths.modelsURL),
            let entry = models["providers"]?[providerID]
        {
            baseURL = entry["baseUrl"]?.stringValue ?? ""
        }
        return AgentSnapshot(baseURL: baseURL, model: model, providerID: providerID)
    }

    public func apply(_ request: AgentApplyRequest) throws -> AgentApplyResult {
        let toolID = AgentProviderID.id(for: request.provider)
        let baseURL = OpenAIDialect.baseURL(for: request.provider)
        let context = request.effectiveContextValue
        let edit = JSONFileEdit(backupsDir: paths.backupsDir)

        var written: [URL] = []
        var backups: [URL] = []
        do {
            backups.append(try edit.edit(paths.modelsURL) { root in
                try Self.mergedModelsConfig(
                    root,
                    toolID: toolID,
                    name: request.provider.name,
                    baseURL: baseURL,
                    apiKey: request.provider.apiKey,
                    modelID: request.modelID,
                    context: context
                )
            })
            written.append(paths.modelsURL)
            backups.append(try edit.edit(paths.settingsURL) { root in
                try Self.mergedSettings(root, toolID: toolID, modelID: request.modelID)
            })
            written.append(paths.settingsURL)
        } catch let error as JSONParseError {
            // Which file failed is not on the error; report the one not yet written.
            let failed = written.isEmpty ? paths.modelsURL : paths.settingsURL
            throw AgentFileError.decodeFailure(failed, error)
        } catch let failure as FileFailure {
            throw APIError.decoding(failure.localizedDescription)
        }

        return AgentApplyResult(
            target: .pi,
            writtenFiles: written,
            backups: backups,
            toolProviderID: toolID
        )
    }

    // MARK: Merge logic (pure, unit-tested)

    /// models.json shape: `{ "providers": { "<id>": { name, baseUrl, api,
    /// apiKey, models: [ { id, contextWindow, … } ] } } }`.
    static func mergedModelsConfig(
        _ root: JSONValue,
        toolID: String,
        name: String,
        baseURL: String,
        apiKey: String,
        modelID: String,
        context: Int64?
    ) throws -> JSONValue {
        guard var rootPairs = root.objectPairs else {
            throw APIError.decoding("pi models.json must contain a JSON object")
        }
        var providers = root["providers"] ?? .object([])
        guard providers.objectPairs != nil else {
            throw APIError.decoding("pi models.json 'providers' must be a JSON object")
        }

        var entry = providers[toolID] ?? .object([])
        guard entry.objectPairs != nil else {
            throw APIError.decoding("pi models.json provider '\(toolID)' must be a JSON object")
        }
        entry.setValue(.string(name), forKey: "name")
        entry.setValue(.string(baseURL), forKey: "baseUrl")
        entry.setValue(.string(api), forKey: "api")
        entry.setValue(.string(apiKey), forKey: "apiKey")

        var models = entry["models"]?.arrayValues ?? []
        guard entry["models"] == nil || entry["models"]?.arrayValues != nil else {
            throw APIError.decoding("pi models.json '\(toolID).models' must be an array")
        }
        if let index = models.firstIndex(where: { $0["id"]?.stringValue == modelID }) {
            // Update only the fields we manage; user-tuned fields (reasoning,
            // maxTokens, cost, headers…) survive.
            var row = models[index]
            if let context { row.setValue(.int(context), forKey: "contextWindow") }
            models[index] = row
        } else {
            var row = JSONValue.makeObject([("id", .string(modelID))])
            if let context { row.setValue(.int(context), forKey: "contextWindow") }
            models.append(row)
        }
        entry.setValue(.array(models), forKey: "models")

        providers.setValue(entry, forKey: toolID)
        if let index = rootPairs.firstIndex(where: { $0.key == "providers" }) {
            rootPairs[index] = JSONPair(key: "providers", value: providers)
        } else {
            rootPairs.append(JSONPair(key: "providers", value: providers))
        }
        return .object(rootPairs)
    }

    /// settings.json: only `defaultProvider` and `defaultModel` are managed.
    static func mergedSettings(_ root: JSONValue, toolID: String, modelID: String) throws -> JSONValue {
        guard root.objectPairs != nil else {
            throw APIError.decoding("pi settings.json must contain a JSON object")
        }
        var settings = root
        settings.setValue(.string(toolID), forKey: "defaultProvider")
        settings.setValue(.string(modelID), forKey: "defaultModel")
        return settings
    }

    private func readJSON(_ url: URL) -> JSONValue? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let value = try? JSONValue.parse(data)
        else { return nil }
        return value
    }
}
