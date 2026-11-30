import Foundation

/// A CLI agent whose config the switch flow can update. One case per tool.
public enum AgentTarget: String, CaseIterable, Codable, Sendable, Equatable {
    case claude
    case pi
    case opencode

    public var label: String {
        switch self {
        case .claude: return "Claude Code"
        case .pi: return "Pi"
        case .opencode: return "OpenCode"
        }
    }
}

/// The provider/model an agent is currently pointed at.
public struct AgentSnapshot: Sendable, Equatable {
    public let baseURL: String
    public let model: String
    /// Provider id inside the agent's own config, when the concept exists.
    public let providerID: String?

    public init(baseURL: String, model: String, providerID: String? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.providerID = providerID
    }

    public var normalizedBaseURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

public struct AgentApplyRequest: Sendable {
    public var provider: ProviderConfiguration
    public var modelID: String
    /// Effective context window for the model; may be empty or non-numeric,
    /// in which case targets that store numeric limits skip the field.
    public var contextTokens: String

    public init(provider: ProviderConfiguration, modelID: String, contextTokens: String = "") {
        self.provider = provider
        self.modelID = modelID
        self.contextTokens = contextTokens
    }

    public var contextValue: Int64? {
        let trimmed = contextTokens.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int64(trimmed), value > 0 else { return nil }
        return value
    }

    /// Same resolution order Claude's env mapping uses: explicit request
    /// value, then the provider's per-model/default context annotation.
    public var effectiveContextValue: Int64? {
        if let contextValue { return contextValue }
        let fallback = provider.contextTokens(for: modelID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int64(fallback), value > 0 else { return nil }
        return value
    }
}

public struct AgentApplyResult: Sendable, Equatable {
    public let target: AgentTarget
    public let writtenFiles: [URL]
    public let backups: [URL]
    /// Provider id this write created/updated inside the agent's config
    /// (`localswap-…` for Pi/OpenCode, nil for Claude's env block).
    public let toolProviderID: String?

    public init(
        target: AgentTarget,
        writtenFiles: [URL],
        backups: [URL],
        toolProviderID: String? = nil
    ) {
        self.target = target
        self.writtenFiles = writtenFiles
        self.backups = backups
        self.toolProviderID = toolProviderID
    }
}

/// One agent config target: reads the agent's current model and rewrites it
/// for a provider/model pair. Implementations merge into the agent's own JSON
/// files, preserve every key they do not manage, back up before writing, and
/// refuse (never rewrite) files that are not plain JSON.
public protocol AgentConfigWriter: Sendable {
    var target: AgentTarget { get }
    func isInstalled() -> Bool
    func snapshot() -> AgentSnapshot?
    func apply(_ request: AgentApplyRequest) throws -> AgentApplyResult
    /// Files this target reads/writes, in write order. Existence is not
    /// guaranteed; used for confirm-sheet path lists and diagnostics.
    var configFiles: [URL] { get }
}

public extension AgentTarget {
    /// Per-tool restart instruction shown after writes and in reminders.
    var restartNote: String {
        switch self {
        case .claude:
            return "Restart Claude Code (or open a new session) to apply."
        case .pi:
            return "Restart any running pi session to pick up the new default model."
        case .opencode:
            return "Restart any running opencode TUI to pick up the new model."
        }
    }

    /// Key-scope sentence for the confirm sheet: exactly what may change.
    func scopeNote(toolProviderID: String?) -> String {
        switch self {
        case .claude:
            return "env block (ANTHROPIC_*, API_TIMEOUT_MS, CLAUDE_CODE_MAX_CONTEXT_TOKENS)"
        case .pi:
            return "providers.\(toolProviderID ?? "localswap-*") entry + defaultProvider/defaultModel"
        case .opencode:
            return "providers.\(toolProviderID ?? "localswap-*") entry + top-level model"
        }
    }
}

/// Namespaced provider id so our blocks never collide with agent built-ins or
/// user-authored provider entries. Derived from the provider display name,
/// which the registry validates as unique.
public enum AgentProviderID {
    public static func id(for provider: ProviderConfiguration) -> String {
        var out = ""
        var lastWasDash = false
        for character in provider.name.lowercased() {
            if character.isLetter || character.isNumber {
                out.append(character)
                lastWasDash = false
            } else if !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
        }
        var trimmed = out
        while trimmed.hasPrefix("-") { trimmed.removeFirst() }
        while trimmed.hasSuffix("-") { trimmed.removeLast() }
        return "localswap-\(trimmed.isEmpty ? "provider" : trimmed)"
    }
}

/// Per-target entry of `~/.model-switch.json` `targets`. `agentDir` (Pi) and
/// `configURL` (OpenCode) are user overrides; nil uses the discovered default.
public struct AgentTargetSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var agentDir: String?
    public var configURL: String?

    public init(enabled: Bool, agentDir: String? = nil, configURL: String? = nil) {
        self.enabled = enabled
        self.agentDir = agentDir
        self.configURL = configURL
    }

    /// Upgrade default: Claude Code on, everything else opted out.
    public static func defaultValue(for target: AgentTarget) -> AgentTargetSettings {
        AgentTargetSettings(enabled: target == .claude)
    }

    public static var defaults: [AgentTarget: AgentTargetSettings] {
        Dictionary(uniqueKeysWithValues: AgentTarget.allCases.map { ($0, defaultValue(for: $0)) })
    }

    public var agentDirURL: URL? { Self.expand(agentDir) }
    public var configURLValue: URL? { Self.expand(configURL) }

    /// `~` and `~/…` expand against the app's home, like the other paths.
    static func expand(_ raw: String?) -> URL? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, agentDir, configURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A hand-written entry without "enabled" stays opted-out (spec rule 1).
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        agentDir = try container.decodeIfPresent(String.self, forKey: .agentDir)
        configURL = try container.decodeIfPresent(String.self, forKey: .configURL)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encodeIfPresent(agentDir, forKey: .agentDir)
        try container.encodeIfPresent(configURL, forKey: .configURL)
    }
}

/// Builds the config writer for one enabled target, honoring the user's
/// directory overrides. Pi/OpenCode fall back to their discovered defaults
/// (`PI_CODING_AGENT_DIR`, `XDG_CONFIG_HOME`) when no override is stored.
public enum AgentTargets {
    public static func writer(
        for target: AgentTarget,
        claudePaths: AppPaths,
        settings: AgentTargetSettings
    ) -> any AgentConfigWriter {
        switch target {
        case .claude:
            return ClaudeCodeAdapter(paths: claudePaths)
        case .pi:
            if let dir = settings.agentDirURL {
                return PiAdapter(paths: PiPaths(agentDir: dir))
            }
            return PiAdapter(paths: .default())
        case .opencode:
            if let url = settings.configURLValue {
                return OpenCodeAdapter(paths: OpenCodePaths(
                    configDir: url.deletingLastPathComponent(),
                    configURL: url
                ))
            }
            return OpenCodeAdapter(paths: .default())
        }
    }
}

/// Shared OpenAI-dialect base URL: the normalized provider URL with a trailing
/// `/v1`, appended only when absent. Both Pi (`openai-completions`) and
/// OpenCode (`@opencode/ai/providers/openai-compatible`) speak to servers at
/// the OpenAI-compatible root.
public enum OpenAIDialect {
    public static func baseURL(for provider: ProviderConfiguration) -> String {
        let base = provider.normalizedBaseURL
        return base.hasSuffix("/v1") ? base : base + "/v1"
    }
}
