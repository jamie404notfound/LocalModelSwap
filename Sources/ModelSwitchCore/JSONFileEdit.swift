import Foundation

/// The shared read → transform → backup → atomic-write cycle behind every
/// agent config rewrite. Backups land in one directory per tool, are named
/// `<file>.<yyyyMMdd-HHmmss>.bak`, and the directory is pruned to the newest
/// 20 entries of the edited file. File mode is preserved. Parse and IO
/// failures are rethrown as an actionable error naming the file being edited.
public struct JSONFileEdit: Sendable {
    public let backupsDir: URL

    public init(backupsDir: URL) {
        self.backupsDir = backupsDir
    }

    /// Reads `url` (or `{}` when absent), applies `transform`, backs up the
    /// original bytes, and writes the result pretty-printed with a trailing
    /// newline. Returns the backup URL. On transform or parse failure nothing
    /// is created or written.
    @discardableResult
    public func edit(
        _ url: URL,
        now: Date = Date(),
        transform: (JSONValue) throws -> JSONValue
    ) throws -> URL {
        do {
            return try rewrite(url, now: now, transform: transform)
        } catch let error as JSONParseError {
            throw AgentFileError.decodeFailure(url, error)
        } catch let failure as FileFailure {
            throw APIError.decoding(failure.localizedDescription)
        }
    }

    private func rewrite(
        _ url: URL,
        now: Date,
        transform: (JSONValue) throws -> JSONValue
    ) throws -> URL {
        let originalData: Data
        let fileMode: Int
        if FileManager.default.fileExists(atPath: url.path) {
            originalData = try AtomicFile.read(url)
            fileMode = AtomicFile.mode(of: url) ?? 0o644
        } else {
            originalData = Data("{}".utf8)
            fileMode = 0o644
        }

        let original = try JSONValue.parse(originalData)
        let rewritten = try transform(original)

        do {
            try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        } catch {
            throw FileFailure.createDirectoryFailed(backupsDir.path)
        }

        let stamp = Self.timestampFormatter.string(from: now)
        let backup = backupsDir.appendingPathComponent("\(url.lastPathComponent).\(stamp).bak")
        try AtomicFile.write(originalData, to: backup, mode: fileMode)

        var output = try rewritten.serializedData(pretty: true, sortedKeys: false)
        output.append(0x0A)
        try AtomicFile.write(output, to: url, mode: fileMode)

        Self.pruneBackups(in: backupsDir, file: url.lastPathComponent, keep: 20)
        return backup
    }

    public static func pruneBackups(in directory: URL, file: String, keep: Int) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let prefix = "\(file)."
        let backups = names
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".bak") }
            .sorted()
        guard backups.count > keep else { return }
        for name in backups.prefix(backups.count - keep) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}

/// Turns a parse failure on an agent config file into an actionable message.
/// Pi and OpenCode both accept JSONC; we do not, so a commented file must be
/// converted by the user instead of being silently stripped.
public enum AgentFileError {
    public static func decodeFailure(_ url: URL, _ error: JSONParseError) -> APIError {
        APIError.decoding(
            "\(url.path) is not plain JSON (comments or trailing commas are not rewritten). "
                + "Convert it to plain JSON first. \(error.message)"
        )
    }
}
