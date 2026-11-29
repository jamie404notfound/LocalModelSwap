import Foundation

/// What the UI shows per agent target: is the tool present, what model is it
/// pointed at now, and is anything about its config going to block a switch.
public struct AgentStatus: Sendable, Equatable {
    /// True when the tool's config dir exists (the same test the adapters use
    /// before writing).
    public var installed: Bool
    /// True when the tool's executable was found on PATH or in the usual user
    /// install dirs. A tool can be installed without config (first write
    /// creates it) or have config without a binary (moved/removed install).
    public var binaryFound: Bool
    public var snapshot: AgentSnapshot?
    /// Set when a config file exists but is not plain JSON: the switch will be
    /// refused for this target until the user converts it. (Claude's own
    /// settings.json problems surface through `settingsError`, not here.)
    public var warning: String?
    /// Non-blocking note: something looks odd but the switch will still work.
    public var advisory: String?

    public init(
        installed: Bool,
        binaryFound: Bool = false,
        snapshot: AgentSnapshot?,
        warning: String? = nil,
        advisory: String? = nil
    ) {
        self.installed = installed
        self.binaryFound = binaryFound
        self.snapshot = snapshot
        self.warning = warning
        self.advisory = advisory
    }
}

/// Finds the agent's CLI binary so "installed" does not depend on config dirs
/// alone. GUI processes get a short PATH, so the common user install dirs are
/// always searched too.
public enum AgentToolLocator {
    public static func binaryNames(for target: AgentTarget) -> [String] {
        switch target {
        case .claude: return ["claude"]
        case .pi: return ["pi"]
        case .opencode: return ["opencode"]
        }
    }

    public static func findBinary(
        for target: AgentTarget,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        extraDirs: [String]? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        let home = fileManager.homeDirectoryForCurrentUser
        var dirs = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        dirs += extraDirs ?? [
            home.appendingPathComponent(".local/bin", isDirectory: true).path,
            home.appendingPathComponent(".opencode/bin", isDirectory: true).path,
            "/usr/local/bin",
            "/opt/homebrew/bin",
        ]
        for name in binaryNames(for: target) {
            for dir in dirs {
                let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name)
                if fileManager.isExecutableFile(atPath: url.path) {
                    return url
                }
            }
        }
        return nil
    }
}

public enum AgentDiagnostics {
    public static func status(
        for target: AgentTarget,
        claudePaths: AppPaths,
        settings: AgentTargetSettings
    ) -> AgentStatus {
        let writer = AgentTargets.writer(for: target, claudePaths: claudePaths, settings: settings)
        var status = AgentStatus(
            installed: writer.isInstalled(),
            binaryFound: AgentToolLocator.findBinary(for: target) != nil,
            snapshot: writer.snapshot()
        )
        guard target != .claude else { return status }

        let fileManager = FileManager.default
        for url in writer.configFiles where fileManager.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            guard let root = try? JSONValue.parse(data) else {
                status.warning = "\(url.path) is not plain JSON (comments or trailing commas are not rewritten). Convert it to plain JSON first; switching to \(target.label) refuses until then."
                break
            }
            if target == .opencode {
                let legacy = Set(root["provider"]?.objectPairs?.map(\.key) ?? [])
                let current = Set(root["providers"]?.objectPairs?.map(\.key) ?? [])
                let overlap = legacy.intersection(current).sorted()
                if !overlap.isEmpty {
                    status.advisory = "OpenCode config has provider ids in both the legacy `provider` and current `providers` blocks (\(overlap.joined(separator: ", "))). OpenCode may prefer the legacy entry; consider removing it."
                }
            }
        }
        return status
    }
}
