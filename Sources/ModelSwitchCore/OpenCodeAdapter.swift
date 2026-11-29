import Foundation

/// Locations of OpenCode's global config. Default global file:
/// `~/.config/opencode/opencode.json` (`XDG_CONFIG_HOME` respected); the
/// `.jsonc` variant is honored when it is the file that exists. A
/// user-provided `configURL` override takes precedence.
public struct OpenCodePaths: Sendable, Equatable {
    public var configDir: URL
    public var explicitConfigURL: URL?

    public init(configDir: URL? = nil, configURL: URL? = nil) {
        self.configDir = configDir ?? OpenCodePaths.defaultConfigDir()
        self.explicitConfigURL = configURL
    }

    public static func defaultConfigDir() -> URL {
        let environment = ProcessInfo.processInfo.environment
        let base: URL
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config", isDirectory: true)
        }
        return base.appendingPathComponent("opencode", isDirectory: true)
    }

    public static func `default`() -> OpenCodePaths { OpenCodePaths() }

    /// Resolve at call time: explicit override → existing `.json` → existing
    /// `.jsonc` → create `.json`.
    public func resolvedConfigURL(fileManager: FileManager = .default) -> URL {
        if let explicitConfigURL { return explicitConfigURL }
        let plain = configDir.appendingPathComponent("opencode.json")
        if fileManager.fileExists(atPath: plain.path) { return plain }
        let jsonc = configDir.appendingPathComponent("opencode.jsonc")
        if fileManager.fileExists(atPath: jsonc.path) { return jsonc }
        return plain
    }

    public var backupsDir: URL {
        configDir.appendingPathComponent("backups", isDirectory: true)
    }
}

/// Upserts the `localswap-*` provider block in OpenCode's global config and
/// points the top-level `model` at the switched model. Project-local
/// `opencode.json(c)` files shadow the global one and are never written.
public struct OpenCodeAdapter: AgentConfigWriter {
    public static let package = "@opencode/ai/providers/openai-compatible"
    public static let schemaURL = "https://opencode.ai/config.json"

    public let paths: OpenCodePaths

    public init(paths: OpenCodePaths) {
        self.paths = paths
    }

    public var target: AgentTarget { .opencode }

    public func isInstalled() -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: paths.configDir.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    public var configFiles: [URL] { [paths.resolvedConfigURL()] }

    public func snapshot() -> AgentSnapshot? {
        let url = paths.resolvedConfigURL()
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let root = try? JSONValue.parse(data)
        else { return nil }
        return Self.snapshot(from: root)
    }

    public func apply(_ request: AgentApplyRequest) throws -> AgentApplyResult {
        let toolID = AgentProviderID.id(for: request.provider)
        let context = request.effectiveContextValue
        let url = paths.resolvedConfigURL()
        let edit = JSONFileEdit(backupsDir: paths.backupsDir)
        let provider = request.provider

        let backup: URL
        do {
            backup = try edit.edit(url) { root in
                try Self.mergedConfig(
                    root,
                    toolID: toolID,
                    name: provider.name,
                    baseURL: OpenAIDialect.baseURL(for: provider),
                    apiKey: provider.apiKey,
                    modelID: request.modelID,
                    context: context
                )
            }
        } catch let error as JSONParseError {
            throw AgentFileError.decodeFailure(url, error)
        } catch let failure as FileFailure {
            throw APIError.decoding(failure.localizedDescription)
        }

        return AgentApplyResult(
            target: .opencode,
            writtenFiles: [url],
            backups: [backup],
            toolProviderID: toolID
        )
    }

    // MARK: Merge logic (pure, unit-tested)

    /// v2 shape: `{ "providers": { "<id>": { name, package,
    /// settings: { baseURL, apiKey }, models: { "<model>": { limit: {
    /// context } } } } }, "model": "<id>/<model>" }`. Unknown keys everywhere
    /// and legacy `provider` blocks are left untouched.
    static func mergedConfig(
        _ root: JSONValue,
        toolID: String,
        name: String,
        baseURL: String,
        apiKey: String,
        modelID: String,
        context: Int64?
    ) throws -> JSONValue {
        guard root.objectPairs != nil else {
            throw APIError.decoding("opencode config must contain a JSON object")
        }
        var config = root
        if config["providers"] == nil, config["$schema"] == nil, config["model"] == nil,
           config["provider"] == nil {
            // Fresh file: help editors with the schema reference.
            config.setValue(.string(schemaURL), forKey: "$schema")
        }

        var providers = config["providers"] ?? .object([])
        guard providers.objectPairs != nil else {
            throw APIError.decoding("opencode config 'providers' must be a JSON object")
        }

        var entry = providers[toolID] ?? .object([])
        guard entry.objectPairs != nil else {
            throw APIError.decoding("opencode config provider '\(toolID)' must be a JSON object")
        }
        entry.setValue(.string(name), forKey: "name")
        entry.setValue(.string(`package`), forKey: "package")

        var settings = entry["settings"] ?? .object([])
        guard settings.objectPairs != nil else {
            throw APIError.decoding("opencode config '\(toolID).settings' must be a JSON object")
        }
        settings.setValue(.string(baseURL), forKey: "baseURL")
        settings.setValue(.string(apiKey), forKey: "apiKey")
        entry.setValue(settings, forKey: "settings")

        var models = entry["models"] ?? .object([])
        guard models.objectPairs != nil else {
            throw APIError.decoding("opencode config '\(toolID).models' must be a JSON object")
        }
        var modelEntry = models[modelID] ?? .object([])
        guard modelEntry.objectPairs != nil else {
            throw APIError.decoding("opencode config model '\(modelID)' must be a JSON object")
        }
        if let context {
            var limit = modelEntry["limit"] ?? .object([])
            guard limit.objectPairs != nil else {
                throw APIError.decoding("opencode config model '\(modelID).limit' must be a JSON object")
            }
            limit.setValue(.int(context), forKey: "context")
            modelEntry.setValue(limit, forKey: "limit")
        }
        models.setValue(modelEntry, forKey: modelID)
        entry.setValue(models, forKey: "models")

        providers.setValue(entry, forKey: toolID)
        config.setValue(providers, forKey: "providers")
        config.setValue(.string("\(toolID)/\(modelID)"), forKey: "model")
        return config
    }

    static func snapshot(from root: JSONValue) -> AgentSnapshot? {
        var providerID: String?
        var model: String?
        if let reference = root["model"]?.stringValue {
            let parts = reference.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            providerID = String(parts[0])
            model = String(parts[1])
        } else if let value = root["model"], value.objectPairs != nil {
            guard
                let pid = value["providerID"]?.stringValue,
                let id = value["model"]?.stringValue
            else { return nil }
            providerID = pid
            model = id
        } else {
            return nil
        }
        guard let providerID, let model else { return nil }

        var baseURL = ""
        if let entry = root["providers"]?[providerID] {
            baseURL = entry["settings"]?["baseURL"]?.stringValue ?? ""
            if baseURL.isEmpty {
                // Legacy `provider`/`options` shape still parsed by OpenCode.
                baseURL = root["provider"]?[providerID]?["options"]?["baseURL"]?.stringValue ?? ""
            }
        } else if let entry = root["provider"]?[providerID] {
            baseURL = entry["options"]?["baseURL"]?.stringValue ?? ""
        }
        // Report the server base, not the OpenAI root.
        if baseURL.hasSuffix("/v1") { baseURL = String(baseURL.dropLast(3)) }
        return AgentSnapshot(baseURL: baseURL, model: model, providerID: providerID)
    }
}
