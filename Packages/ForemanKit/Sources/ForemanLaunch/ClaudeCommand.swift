import Foundation
import ForemanStore

/// Builds the `claude` command lines Execute and Resume type into the terminal.
public enum ClaudeCommand {
    /// Environment variable carrying the feature id into the session (read by foreman-mcp and the plugin's hook).
    public static let featureIdKey = "FOREMAN_FEATURE_ID"
    /// Environment variable carrying the claude session id (foreman-mcp authors notes `claude:<first 8 chars>`).
    public static let sessionIdKey = "FOREMAN_SESSION_ID"
    /// The longest title (in characters) put into a command line; longer ones are cut with `…`. The session reads the
    /// full title with `get_feature`, so the line stays short however long the title is.
    public static let titleLimit = 120

    /// `claude --dangerously-skip-permissions --session-id <uuid> -n '<name>' [--worktree <name>] <extra> '<prompt>'`
    /// in `project.repoPath`.
    public static func start(feature: Feature, project: Project, sessionId: UUID, databasePath: String) -> LaunchSpec {
        let id = feature.id ?? 0
        let session = sessionId.uuidString.lowercased()
        var words = [
            "claude", "--dangerously-skip-permissions",
            "--session-id", shellArgument(session),
            "-n", shellQuote("foreman #\(id) \(lineTitle(feature.title))"),
        ]
        if project.useWorktree {
            words += ["--worktree", shellArgument(feature.worktreeName)]
        }
        let extra = project.extraClaudeArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extra.isEmpty { words.append(extra) }
        words.append(shellQuote(prompt(feature: feature, project: project)))
        return LaunchSpec(
            featureId: id,
            tabTitle: tabTitle(feature),
            workingDirectory: project.repoPath,
            commandLine: words.joined(separator: " "),
            environment: environment(featureId: id, sessionId: session, databasePath: databasePath))
    }

    /// `claude --dangerously-skip-permissions --resume <uuid> <extra>` in the run's worktree (if it exists) or its
    /// working directory.
    public static func resume(run: Run, feature: Feature, project: Project, databasePath: String) -> LaunchSpec {
        let id = feature.id ?? run.featureId
        var words = ["claude", "--dangerously-skip-permissions", "--resume", shellArgument(run.sessionId)]
        let extra = project.extraClaudeArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extra.isEmpty { words.append(extra) }
        return LaunchSpec(
            featureId: id,
            tabTitle: tabTitle(feature),
            workingDirectory: resumeDirectory(run: run, project: project),
            commandLine: words.joined(separator: " "),
            environment: environment(featureId: id, sessionId: run.sessionId, databasePath: databasePath))
    }

    /// `<repoPath>/.claude/worktrees/<run.worktreeName>` if that directory exists, otherwise `run.workingDirectory`.
    public static func resumeDirectory(
        run: Run, project: Project, directoryExists: (String) -> Bool = ClaudeCommand.directoryExists
    ) -> String {
        if let name = run.worktreeName, !name.isEmpty {
            let path = (project.repoPath as NSString).appendingPathComponent(".claude/worktrees/\(name)")
            if directoryExists(path) { return path }
        }
        return run.workingDirectory
    }

    /// The short first prompt: which feature, fetch it with get_feature, log with add_note, the definition of done.
    public static func prompt(feature: Feature, project: Project) -> String {
        let id = feature.id ?? 0
        return [
            "Implement Foreman feature #\(id) \"\(lineTitle(feature.title))\" in this repo.",
            "Start by calling the foreman MCP tool get_feature for the full spec, notes and definition of done.",
            "Log milestones with add_note.",
            "Ask blocking questions as question notes (add_note with kind question).",
            "File unrelated work with create_feature.",
            "Finish by meeting the definition of done: \(doneInstruction(project.doneKind))",
        ].joined(separator: " ")
    }

    /// The one-line "how to finish" for a project's `DoneKind`.
    public static func doneInstruction(_ kind: DoneKind) -> String {
        switch kind {
        case .pr: "open a PR, then one update_feature call with branch, pr_url and status review."
        case .commit: "commit the work on its own branch, then one update_feature call with branch and status review."
        case .manual: "summarise the result with add_note, then one update_feature call with status review."
        }
    }

    /// `#<id> <title>`, on one line.
    public static func tabTitle(_ feature: Feature) -> String {
        "#\(feature.id ?? 0) \(lineTitle(feature.title))"
    }

    /// The three variables every session gets.
    public static func environment(featureId: Int64, sessionId: String, databasePath: String) -> [String: String] {
        [
            featureIdKey: String(featureId),
            sessionIdKey: sessionId,
            DatabaseLocation.environmentKey: databasePath,
        ]
    }

    /// POSIX single-quote quoting for zsh/bash: `it's` → `'it'\''s'`.
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `value` bare when it is made only of characters no shell treats specially, otherwise `shellQuote(value)`.
    public static func shellArgument(_ value: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:@%+,")
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return shellQuote(value)
    }

    /// The title on one line (runs of whitespace, newlines included, become one space), at most `titleLimit` long.
    static func lineTitle(_ title: String) -> String {
        let words = title.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let line = words.joined(separator: " ")
        guard line.count > titleLimit else { return line }
        return String(line.prefix(titleLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
