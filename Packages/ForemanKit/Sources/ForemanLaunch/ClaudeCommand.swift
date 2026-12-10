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

    /// The settings a session of `feature` runs with. Each one (model, effort) is the first set of the feature's
    /// own, the bulk Execute's override (`batch`), the project's, and the app's global default (`global`); see
    /// `SessionSettings.resolve`. Unset ones pass no flag, so claude uses its own default. Blank or control-only
    /// models count as unset; the model is sanitized.
    public static func resolveSettings(
        feature: Feature, batch: SessionSettings = .none, project: Project, global: SessionSettings = .none
    ) -> SessionSettings {
        SessionSettings.resolve(
            feature: launchable(feature.sessionSettings), batch: launchable(batch),
            project: launchable(project.sessionSettings), global: launchable(global))
    }

    /// `settings` with its model sanitized (and dropped if that leaves nothing).
    static func launchable(_ settings: SessionSettings) -> SessionSettings {
        SessionSettings(model: settings.model.map(sanitize), effort: settings.effort, subagents: settings.subagents)
    }

    /// `env FOREMAN_…=… claude <extra> [--model <model>] [--effort <effort>] [<agent options>]
    /// [--disable-slash-commands] --dangerously-skip-permissions [--worktree <name>] -n '<name>' --session-id <uuid> '<prompt>'` in
    /// `project.repoPath`.
    ///
    /// The variables go on the command (through `env`), not on the terminal, so they end with the claude process.
    /// The extra args come first: one of them may take several values (`--add-dir a b`), and must not swallow the
    /// prompt, which directly follows the single-value `--session-id`. The agent options (`agentWords`) include the
    /// variadic `--disallowedTools`, so they too come before it.
    ///
    /// The model, effort and subagent policy are `resolveSettings(…)`. For each one that is set, the same option in
    /// the project's extra args is dropped, so the explicit setting wins. With none of them, no custom agents and no
    /// main agent, the line is exactly what it was before them.
    ///
    /// - Parameters:
    ///   - worktreeName: the worktree to use instead of `feature.worktreeName` (a re-executed feature keeps its first
    ///     run's worktree, even after a rename). Ignored when the project doesn't use worktrees.
    ///   - batch: a bulk Execute's overrides (below the feature's own).
    ///   - global: the app's global defaults (below the project's).
    ///   - discoveredAgents: the user's and the repo's agent types (`AgentCatalog.discover`), denied too by a
    ///     `SubagentPolicy.only` that doesn't list them.
    public static func start(
        feature: Feature, project: Project, sessionId: UUID, databasePath: String, worktreeName: String? = nil,
        batch: SessionSettings = .none, global: SessionSettings = .none, discoveredAgents: [String] = []
    ) -> LaunchSpec {
        let id = feature.id ?? 0
        let session = sessionId.uuidString.lowercased()
        let environment = environment(featureId: id, sessionId: session, databasePath: databasePath)
        let settings = resolveSettings(feature: feature, batch: batch, project: project, global: global)
        var words = envWords(environment) + ["claude"]
            + optionWords(project, settings: settings, discoveredAgents: discoveredAgents)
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
            environment: environment,
            settings: settings)
    }

    /// `env FOREMAN_…=… claude <extra> [--model <m>] [--effort <e>] [<agent options>] --dangerously-skip-permissions
    /// --resume <uuid>` in the run's worktree (if it exists) or its working directory.
    ///
    /// The model, effort and subagent policy are the ones the run recorded, whatever the settings say now, so a
    /// resumed session doesn't switch. A run without them gets no flags, as before. The custom agents and main agent
    /// are the project's current ones, like the extra args.
    ///
    /// With a `prompt` (on one line, sanitized), the resumed session starts on it at once: `--resume <uuid> '<prompt>'`.
    public static func resume(
        run: Run, feature: Feature, project: Project, databasePath: String, discoveredAgents: [String] = [],
        prompt: String? = nil
    ) -> LaunchSpec {
        let id = feature.id ?? run.featureId
        let environment = environment(featureId: id, sessionId: run.sessionId, databasePath: databasePath)
        let settings = launchable(run.sessionSettings)
        var words = envWords(environment) + ["claude"]
            + optionWords(project, settings: settings, discoveredAgents: discoveredAgents)
            + ["--dangerously-skip-permissions", "--resume", shellArgument(sanitize(run.sessionId))]
        if let prompt = prompt.map(oneLine), !prompt.isEmpty { words.append(shellQuote(prompt)) }
        return LaunchSpec(
            featureId: id,
            tabTitle: tabTitle(feature),
            workingDirectory: resumeDirectory(run: run, project: project),
            commandLine: line(words),
            environment: environment,
            settings: settings)
    }

    /// `--model <model>` (quoted if it needs it) and `--effort <effort>`, for those that are set.
    static func settingWords(_ settings: SessionSettings) -> [String] {
        var words: [String] = []
        if let model = settings.model { words += ["--model", shellArgument(model)] }
        if let effort = settings.effort { words += ["--effort", effort.rawValue] }
        return words
    }

    /// `env 'FOREMAN_FEATURE_ID=…' 'FOREMAN_SESSION_ID=…' 'FOREMAN_DB=…'` (each word quoted only if it needs it).
    static func envWords(_ environment: [String: String]) -> [String] {
        let keys = [featureIdKey, sessionIdKey, DatabaseLocation.environmentKey]
        return ["env"] + keys.compactMap { key in environment[key].map { shellArgument("\(key)=\($0)") } }
    }

    /// Every option between `claude` and `--dangerously-skip-permissions`: the extra args, `settingWords` and
    /// `agentWords`.
    static func optionWords(_ project: Project, settings: SessionSettings, discoveredAgents: [String] = []) -> [String] {
        var extra = sanitize(project.extraClaudeArgs)
        let agents = agentWords(project, policy: settings.subagents, discoveredAgents: discoveredAgents, extra: &extra)
        let bare = project.disableSlashCommands ? ["--disable-slash-commands"] : []
        return extraWords(extra, settings: settings) + settingWords(settings) + agents + bare
    }

    /// The extra args (`extra`: the project's, as typed, shell syntax with its quoting, sanitized); none if blank.
    /// For each setting the line passes itself, the extra args' copies of that option are dropped.
    static func extraWords(_ extra: String, settings: SessionSettings = .none) -> [String] {
        var extra = extra
        if settings.model != nil { extra = ClaudeOptions.extract("--model", fromExtraArgs: extra).remaining }
        if settings.effort != nil { extra = ClaudeOptions.extract("--effort", fromExtraArgs: extra).remaining }
        extra = extra.trimmingCharacters(in: .whitespaces)
        return extra.isEmpty ? [] : [extra]
    }

    /// The project's custom agents and main agent, and the subagent policy, as options:
    /// - `--agents '<json>'`: the custom agents, compacted to one line (`CustomAgents.compact`).
    /// - `--agent <name>`: the main agent.
    /// - `.off` (or `.only` with no types): `--disallowedTools Agent`, which removes the Agent tool.
    /// - `.only`: `--disallowedTools 'Agent(<type>)'…` for every known type it doesn't list (enforced), and
    ///   `--append-system-prompt '<advice>'` naming the allowed types (advice, for types Foreman doesn't know).
    /// - `.allowed` or unset: nothing.
    ///
    /// The extra args' own `--agents` / `--agent` are dropped from `extra` when the project sets them. claude keeps
    /// only the last `--append-system-prompt`, so a literal one in `extra` is moved into ours; one the shell would
    /// expand is kept, and the advice dropped. (`--disallowedTools` flags add up, so the extra args' stay.)
    static func agentWords(
        _ project: Project, policy: SubagentPolicy?, discoveredAgents: [String], extra: inout String
    ) -> [String] {
        var words: [String] = []
        if let json = CustomAgents.compact(project.customAgents) {
            extra = ClaudeOptions.extract("--agents", fromExtraArgs: extra).remaining
            words += ["--agents", shellQuote(sanitize(json))]
        }
        if let main = ClaudeModel.normalise(project.mainAgent.map(sanitize)) {
            extra = ClaudeOptions.extract("--agent", fromExtraArgs: extra).remaining
            words += ["--agent", shellArgument(main)]
        }
        guard let policy else { return words }
        if policy.deniesAll {
            return words + ["--disallowedTools", "Agent"]
        }
        guard policy.mode == .only else { return words }
        let known = AgentCatalog.knownTypes(project: project, discovered: discoveredAgents)
        let denied = AgentCatalog.deniedTypes(policy, known: known)
        if !denied.isEmpty {
            words += ["--disallowedTools"] + denied.map { shellQuote(sanitize("Agent(\($0))")) }
        }
        var advice: String? = subagentAdvice(policy.types)
        if ClaudeOptions.contains("--append-system-prompt", in: extra) {
            let found = ClaudeOptions.extract("--append-system-prompt", fromExtraArgs: extra)
            if found.isLiteral {
                extra = found.remaining
                advice = [found.value, advice].compactMap(\.self).joined(separator: " ")
            } else {
                advice = nil
            }
        }
        if let advice { words += ["--append-system-prompt", shellQuote(sanitize(advice))] }
        return words
    }

    /// The system-prompt advice for a `.only` policy.
    static func subagentAdvice(_ types: [String]) -> String {
        "Foreman's subagent policy for this session: start subagents (the Agent tool) only of these types: "
            + types.joined(separator: ", ") + ". Don't start any other type of subagent."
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
            stepsInstruction(Workflow.steps(project: project, feature: feature), stages: [.beforeStart, .beforeReview]),
            "Ask blocking questions as question notes (add_note with kind question).",
            "File unrelated work with create_feature.",
            "Finish by meeting the definition of done: \(doneInstruction(project.doneKind))",
        ].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// One sentence per stage in `stages` listing its steps, then how to log them; empty without any.
    static func stepsInstruction(_ steps: [WorkflowStep], stages: [WorkflowStage]) -> String {
        let sentences = stages.compactMap { stage -> String? in
            let labels = steps.filter { $0.stage == stage }.map(\.label)
            return labels.isEmpty ? nil : "Workflow steps \(stage.title.lowercased()): \(labels.joined(separator: ", "))."
        }
        return sentences.isEmpty ? "" : (sentences + [Workflow.instructions]).joined(separator: " ")
    }

    /// What a session is told when the user sends its feature back from review: the note (on one line, if any), and
    /// to make the changes and finish again. The same text is typed into a live session or starts a resumed one.
    public static func sendBackPrompt(feature: Feature, project: Project, note: String) -> String {
        var note = oneLine(note)
        if let last = note.last, !".!?".contains(last) { note += "." }
        return sanitize([
            "Foreman feature #\(feature.id ?? 0) was sent back from review for changes"
                + (note.isEmpty ? " (no note: get_feature and the PR's checks and comments say what)." : ": \(note)"),
            stepsInstruction(Workflow.steps(project: project, feature: feature), stages: [.afterFeedback]),
            "Make the changes and log them with add_note, then finish again: \(doneInstruction(project.doneKind))",
        ].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// `text` sanitized, with every run of whitespace (newlines included) made one space, trimmed.
    static func oneLine(_ text: String) -> String {
        sanitize(text).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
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
        let line = oneLine(title)
        guard line.count > titleLimit else { return line }
        return String(line.prefix(titleLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
