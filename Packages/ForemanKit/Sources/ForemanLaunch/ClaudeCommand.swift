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

    /// `env FOREMAN_…=… claude <extra> --dangerously-skip-permissions [--worktree <name>] -n '<name>'
    /// --session-id <uuid> '<prompt>'` in `project.repoPath`.
    ///
    /// The variables go on the command (through `env`), not on the terminal, so they end with the claude process.
    /// The extra args come first: one of them may take several values (`--add-dir a b`), and must not swallow the
    /// prompt, which directly follows the single-value `--session-id`.
    ///
    /// - Parameter worktreeName: the worktree to use instead of `feature.worktreeName` (a re-executed feature keeps
    ///   its first run's worktree, even after a rename). Ignored when the project doesn't use worktrees.
    public static func start(
        feature: Feature, project: Project, sessionId: UUID, databasePath: String, worktreeName: String? = nil
    ) -> LaunchSpec {
        let id = feature.id ?? 0
        let session = sessionId.uuidString.lowercased()
        let environment = environment(featureId: id, sessionId: session, databasePath: databasePath)
        var words = envWords(environment) + ["claude"] + extraWords(project)
        words.append("--dangerously-skip-permissions")
        if project.useWorktree {
            let name = worktreeName.map(sanitize).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            words += ["--worktree", shellArgument(name ?? sanitize(feature.worktreeName))]
        }
        words += [
            "-n", shellQuote("foreman #\(id) \(lineTitle(feature.title))"),
            "--session-id", shellArgument(session),
            shellQuote(prompt(feature: feature, project: project)),
        ]
        return LaunchSpec(
            featureId: id,
            tabTitle: tabTitle(feature),
            workingDirectory: project.repoPath,
            commandLine: line(words),
            environment: environment)
    }

    /// `env FOREMAN_…=… claude <extra> --dangerously-skip-permissions --resume <uuid>` in the run's worktree (if it
    /// exists) or its working directory.
    public static func resume(run: Run, feature: Feature, project: Project, databasePath: String) -> LaunchSpec {
        let id = feature.id ?? run.featureId
        let environment = environment(featureId: id, sessionId: run.sessionId, databasePath: databasePath)
        let words = envWords(environment) + ["claude"] + extraWords(project)
            + ["--dangerously-skip-permissions", "--resume", shellArgument(sanitize(run.sessionId))]
        return LaunchSpec(
            featureId: id,
            tabTitle: tabTitle(feature),
            workingDirectory: resumeDirectory(run: run, project: project),
            commandLine: line(words),
            environment: environment)
    }

    /// `env 'FOREMAN_FEATURE_ID=…' 'FOREMAN_SESSION_ID=…' 'FOREMAN_DB=…'` (each word quoted only if it needs it).
    static func envWords(_ environment: [String: String]) -> [String] {
        let keys = [featureIdKey, sessionIdKey, DatabaseLocation.environmentKey]
        return ["env"] + keys.compactMap { key in environment[key].map { shellArgument("\(key)=\($0)") } }
    }

    /// The project's extra args as typed (they are shell syntax, quoting included), sanitized; none if blank.
    static func extraWords(_ project: Project) -> [String] {
        let extra = sanitize(project.extraClaudeArgs).trimmingCharacters(in: .whitespaces)
        return extra.isEmpty ? [] : [extra]
    }

    /// Joins the words into the line typed into the shell. Every piece is sanitized already; this makes sure no
    /// control or format character can reach the terminal's line editor whatever a caller forgot.
    static func line(_ words: [String]) -> String {
        let joined = words.joined(separator: " ")
        assert(!joined.unicodeScalars.contains(where: isUnsafe), "unsanitized text in a command line")
        return sanitize(joined)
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
        return sanitize([
            "Implement Foreman feature #\(id) \"\(lineTitle(feature.title))\" in this repo.",
            "Start by calling the foreman MCP tool get_feature for the full spec, notes and definition of done.",
            "Log milestones with add_note.",
            "Ask blocking questions as question notes (add_note with kind question).",
            "File unrelated work with create_feature.",
            "Finish by meeting the definition of done: \(doneInstruction(project.doneKind))",
        ].joined(separator: " "))
    }

    /// The one-line "how to finish" for a project's `DoneKind`.
    public static func doneInstruction(_ kind: DoneKind) -> String {
        switch kind {
        case .pr: "open a PR, then one update_feature call with branch, pr_url and status review."
        case .commit: "commit the work on its own branch, then one update_feature call with branch and status review."
        case .manual: "summarise the result with add_note, then one update_feature call with status review."
        }
    }

    /// `#<id> <title>`, on one line, sanitized.
    public static func tabTitle(_ feature: Feature) -> String {
        sanitize("#\(feature.id ?? 0) \(lineTitle(feature.title))")
    }

    /// The three variables every session gets (sanitized: they are typed into the shell with the command).
    public static func environment(featureId: Int64, sessionId: String, databasePath: String) -> [String: String] {
        [
            featureIdKey: String(featureId),
            sessionIdKey: sanitize(sessionId),
            DatabaseLocation.environmentKey: sanitize(databasePath),
        ]
    }

    /// `text` with every scalar a terminal or line editor could act on replaced by a space: controls (Cc, which
    /// includes DEL, newlines and tabs), format characters (Cf: zero-width, bidi overrides), and the line and
    /// paragraph separators (Zl, Zp). The command line is *typed* into an interactive shell, so a Ctrl-U or ESC in a
    /// title would edit the line whatever its quoting.
    public static func sanitize(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isUnsafe) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            out.append(isUnsafe(scalar) ? " " : scalar)
        }
        return String(out)
    }

    /// Whether `scalar` is one `sanitize` replaces.
    public static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: scalar.value == 0x7F
        }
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

    /// The title on one line (sanitized; runs of whitespace, newlines included, become one space), at most
    /// `titleLimit` long.
    static func lineTitle(_ title: String) -> String {
        let words = sanitize(title).split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let line = words.joined(separator: " ")
        guard line.count > titleLimit else { return line }
        return String(line.prefix(titleLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
