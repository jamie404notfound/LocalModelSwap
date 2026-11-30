import Foundation

/// Wraps the existing Claude Code pipeline (`SettingsMapping` +
/// `SettingsStore` + `ProviderApplier`) so the switch flow can treat it as one
/// target among several. No behavior of the env-block rewrite changes.
public struct ClaudeCodeAdapter: AgentConfigWriter {
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public var target: AgentTarget { .claude }

    public func isInstalled() -> Bool {
        FileManager.default.fileExists(atPath: paths.claudeDir.path)
    }

    public func snapshot() -> AgentSnapshot? {
        guard let settings = SettingsStore(paths: paths).snapshot() else { return nil }
        return AgentSnapshot(baseURL: settings.baseURL, model: settings.model)
    }

    public var configFiles: [URL] { [paths.settingsURL] }

    public func apply(_ request: AgentApplyRequest) throws -> AgentApplyResult {
        let env = SettingsMapping.environment(
            provider: request.provider,
            model: request.modelID,
            contextTokens: request.contextTokens
        )
        let result = try SettingsStore(paths: paths).apply(providerEnv: env)
        return AgentApplyResult(
            target: .claude,
            writtenFiles: [paths.settingsURL],
            backups: [result.backupURL]
        )
    }
}
