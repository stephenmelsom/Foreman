import Foundation

/// Whether Claude Code trusts a folder. `claude --worktree` refuses to run in a folder whose trust dialog hasn't
/// been accepted ("Workspace trust not yet accepted"), and exits at once, so Execute checks first.
///
/// Claude Code records trust in `~/.claude.json` (or `$CLAUDE_CONFIG_DIR/.claude.json`) as
/// `projects[<path>].hasTrustDialogAccepted`. A trusted parent folder counts. Read-only: Foreman never writes it.
public enum ClaudeTrust {
    public static func configPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return ((dir as NSString).expandingTildeInPath as NSString).appendingPathComponent(".claude.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json").path
    }

    /// True if `path` or one of its parents is trusted. Also true when the config can't be read, so an unexpected
    /// format never blocks Execute (claude then reports the problem itself).
    public static func isTrusted(_ path: String, configPath: String = ClaudeTrust.configPath()) -> Bool {
        guard let data = FileManager.default.contents(atPath: configPath),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let projects = root["projects"] as? [String: Any]
        else { return true }
        var url = URL(fileURLWithPath: path).standardizedFileURL
        while true {
            if let entry = projects[url.path] as? [String: Any], entry["hasTrustDialogAccepted"] as? Bool == true {
                return true
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return false }
            url = parent
        }
    }
}
