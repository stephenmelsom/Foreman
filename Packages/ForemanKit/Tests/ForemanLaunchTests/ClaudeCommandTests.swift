import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@Suite struct ClaudeCommandTests {
    let session = UUID(uuidString: "0F8E2C1A-9B3D-4E5F-A6B7-C8D9E0F1A2B3")!
    let feature = Feature(id: 12, projectId: 1, title: "Add dark mode", status: .ready)

    @Test(arguments: [
        "plain", "it's", "say \"hi\"", "$HOME and $(whoami)", "`date`", "back\\slash", "line one\nline two",
        "tab\there", "naïve café 🚀 日本語", "", "'", "''", "a'b'c", "!history *glob* ~tilde",
    ])
    func shellQuoteRoundTripsThroughZsh(value: String) throws {
        let quoted = ClaudeCommand.shellQuote(value)
        #expect(quoted.hasPrefix("'") && quoted.hasSuffix("'"))
        #expect(try zsh("printf '%s' \(quoted)") == value)
    }

    @Test func shellQuoteForm() {
        #expect(ClaudeCommand.shellQuote("it's") == "'it'\\''s'")
        #expect(ClaudeCommand.shellQuote("") == "''")
        #expect(ClaudeCommand.shellArgument("feat-12-add-dark-mode") == "feat-12-add-dark-mode")
        #expect(ClaudeCommand.shellArgument("has space") == "'has space'")
        #expect(ClaudeCommand.shellArgument("") == "''")
        #expect(ClaudeCommand.shellArgument("$x") == "'$x'")
    }

    @Test func startWithWorktreeAndExtraArgs() {
        let project = Project(
            id: 1, name: "Whittle", repoPath: "/Users/me/Code/Whittle", useWorktree: true,
            extraClaudeArgs: "  --model opus --append-system-prompt \"be brief\" ")
        let spec = ClaudeCommand.start(feature: feature, project: project, sessionId: session, databasePath: "/tmp/f.db")
        let prompt = ClaudeCommand.prompt(feature: feature, project: project)
        #expect(
            spec.commandLine
                == "env FOREMAN_FEATURE_ID=12 FOREMAN_SESSION_ID=0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 FOREMAN_DB=/tmp/f.db "
                + "claude --model opus --append-system-prompt \"be brief\" --dangerously-skip-permissions "
                + "--worktree feat-12-add-dark-mode -n 'foreman #12 Add dark mode' "
                + "--session-id 0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 " + ClaudeCommand.shellQuote(prompt))
        #expect(spec.workingDirectory == "/Users/me/Code/Whittle")
        #expect(spec.tabTitle == "#12 Add dark mode")
        #expect(spec.featureId == 12)
        #expect(
            spec.environment == [
                "FOREMAN_FEATURE_ID": "12",
                "FOREMAN_SESSION_ID": "0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3",
                "FOREMAN_DB": "/tmp/f.db",
            ])
    }

    @Test func startWithoutWorktreeOrExtraArgs() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: false)
        let tricky = Feature(id: 7, projectId: 1, title: "Fix 'quotes' & $vars\nnow")
        let spec = ClaudeCommand.start(feature: tricky, project: project, sessionId: session, databasePath: "/db")
        #expect(!spec.commandLine.contains("--worktree"))
        #expect(spec.commandLine.hasPrefix(
            "env FOREMAN_FEATURE_ID=7 FOREMAN_SESSION_ID=0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 FOREMAN_DB=/db claude "
            + "--dangerously-skip-permissions -n 'foreman #7 Fix '\\''quotes'\\'' & $vars now' "
            + "--session-id 0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 'Implement"))
        #expect(spec.tabTitle == "#7 Fix 'quotes' & $vars now")
        #expect(!spec.commandLine.contains("\n"))
        // The shell sees exactly the words we meant.
        let words = try shellWords(spec.commandLine)
        #expect(words.count == 11)
        #expect(words[6] == "-n")
        #expect(words[7] == "foreman #7 Fix 'quotes' & $vars now")
        #expect(words[10] == ClaudeCommand.prompt(feature: tricky, project: project))
    }

    /// The `FOREMAN_*` variables are on the command (through `env`), quoted when they need it, so they end with
    /// claude instead of staying in the shell.
    @Test func environmentGoesOnTheCommandThroughEnv() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: false)
        let db = "/Users/me/Library/Application Support/Foreman/it's.db"
        let spec = ClaudeCommand.start(feature: feature, project: project, sessionId: session, databasePath: db)
        let words = try shellWords(spec.commandLine)
        #expect(Array(words.prefix(5)) == [
            "env", "FOREMAN_FEATURE_ID=12", "FOREMAN_SESSION_ID=0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3",
            "FOREMAN_DB=\(db)", "claude",
        ])
        #expect(spec.environment["FOREMAN_DB"] == db)

        let run = Run(id: 1, featureId: 12, sessionId: "abc-123", workingDirectory: "/r")
        let resume = ClaudeCommand.resume(run: run, feature: feature, project: project, databasePath: db)
        #expect(try shellWords(resume.commandLine) == [
            "env", "FOREMAN_FEATURE_ID=12", "FOREMAN_SESSION_ID=abc-123", "FOREMAN_DB=\(db)", "claude",
            "--dangerously-skip-permissions", "--resume", "abc-123",
        ])

        // With a prompt, it comes last, on one line.
        let prompted = ClaudeCommand.resume(
            run: run, feature: feature, project: project, databasePath: db, prompt: "Fix 'it'\nnow; $(rm -rf ~)")
        #expect(Array(try shellWords(prompted.commandLine).suffix(3)) == ["--resume", "abc-123", "Fix 'it' now; $(rm -rf ~)"])
        let blank = ClaudeCommand.resume(run: run, feature: feature, project: project, databasePath: db, prompt: " \n ")
        #expect(blank.commandLine == resume.commandLine)
    }

    /// A variadic extra arg (`--add-dir a b …`) can't swallow the prompt: extra args come right after `claude`, and
    /// the prompt directly follows the single-value `--session-id <uuid>`.
    @Test func extraArgsComeBeforeTheFixedFlagsAndThePromptIsLast() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: true, extraClaudeArgs: "--add-dir ../x ../y")
        let spec = ClaudeCommand.start(feature: feature, project: project, sessionId: session, databasePath: "/db")
        let words = try shellWords(spec.commandLine)
        #expect(Array(words[4...]) == [
            "claude", "--add-dir", "../x", "../y", "--dangerously-skip-permissions", "--worktree", "feat-12-add-dark-mode",
            "-n", "foreman #12 Add dark mode", "--session-id", "0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3",
            ClaudeCommand.prompt(feature: feature, project: project),
        ])

        let run = Run(id: 1, featureId: 12, sessionId: "abc-123", workingDirectory: "/r")
        let resume = ClaudeCommand.resume(run: run, feature: feature, project: project, databasePath: "/db")
        #expect(Array(try shellWords(resume.commandLine)[4...]) == [
            "claude", "--add-dir", "../x", "../y", "--dangerously-skip-permissions", "--resume", "abc-123",
        ])
    }

    @Test func worktreeNameOverride() throws {
        let project = Project(id: 1, name: "P", repoPath: "/r", useWorktree: true)
        let renamed = ClaudeCommand.start(
            feature: feature, project: project, sessionId: session, databasePath: "/db", worktreeName: "feat-12-old-name")
        #expect(renamed.commandLine.contains(" --worktree feat-12-old-name -n "))
        let blank = ClaudeCommand.start(
            feature: feature, project: project, sessionId: session, databasePath: "/db", worktreeName: " ")
        #expect(blank.commandLine.contains(" --worktree feat-12-add-dark-mode -n "))
        var plain = project
        plain.useWorktree = false
        let off = ClaudeCommand.start(
            feature: feature, project: plain, sessionId: session, databasePath: "/db", worktreeName: "feat-12-old-name")
        #expect(!off.commandLine.contains("--worktree"))
    }

    /// The line is typed into an interactive shell, where Ctrl-U, Ctrl-C, ESC… edit the line whatever the quoting.
    /// None may reach it, from any piece of user or stored text.
    @Test(arguments: [
        "Fix login\u{15}touch /x/PWNED; : '",  // Ctrl-U kills the line typed so far
        "Stop\u{03}rm -rf ~",  // Ctrl-C
        "Esc\u{1B}[200~paste\u{1B}[201~",  // ESC, bracketed paste markers
        "Line\u{2028}sep\u{2029}para",  // Zl, Zp
        "zero\u{200B}width\u{202E}bidi\u{FEFF}bom",  // Cf
        "del\u{7F}nel\u{85}tab\tcr\rlf\n",  // DEL, C1, tab, CR, LF
    ])
    func controlAndFormatCharactersNeverReachTheLine(evil: String) throws {
        let project = Project(
            id: 1, name: "P", repoPath: "/r", useWorktree: true, extraClaudeArgs: "--model\u{15} opus\u{1B}\u{3}")
        let title = Feature(id: 5, projectId: 1, title: evil)
        let spec = ClaudeCommand.start(
            feature: title, project: project, sessionId: session, databasePath: "/db\u{3}\u{200B}path",
            worktreeName: "feat-5\u{15}old")
        let run = Run(id: 1, featureId: 5, sessionId: "abc\u{15}\u{1B}def", worktreeName: nil, workingDirectory: "/r")
        let resume = ClaudeCommand.resume(run: run, feature: title, project: project, databasePath: "/db\u{2028}x")

        for text in [spec.commandLine, spec.tabTitle, resume.commandLine, resume.tabTitle,
                     ClaudeCommand.prompt(feature: title, project: project)] + Array(spec.environment.values) {
            let bad = text.unicodeScalars.filter { scalar in
                [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
                    || scalar.value == 0x7F
            }
            #expect(bad.isEmpty, "\(bad.map { String($0.value, radix: 16) }) in \(text.debugDescription)")
        }

        // Still quoted correctly: the title is one word, and the prompt is the last.
        let words = try shellWords(spec.commandLine)
        let name = try #require(words.firstIndex(of: "-n"))
        let expectedTitle = "foreman #5 " + ClaudeCommand.lineTitle(evil)
        #expect(words[name + 1] == expectedTitle)
        #expect(!words[name + 1].unicodeScalars.contains { ClaudeCommand.isUnsafe($0) })
        #expect(words.last == ClaudeCommand.prompt(feature: title, project: project))
        #expect(words[words.count - 3] == "--session-id")
        #expect(words.contains("--worktree"))
        #expect(words[try #require(words.firstIndex(of: "--worktree")) + 1] == "feat-5 old")
        #expect(Array(words[4...6]) == ["claude", "--model", "opus"])
        #expect(words[3] == "FOREMAN_DB=/db  path")
        let resumeWords = try shellWords(resume.commandLine)
        #expect(Array(resumeWords.suffix(2)) == ["--resume", "abc  def"])
    }

    @Test func sanitizeReplacesOnlyUnsafeScalars() {
        #expect(ClaudeCommand.sanitize("a\u{15}b\u{1B}c\u{2028}d\u{200B}e\u{7F}f") == "a b c d e f")
        // Letters, marks, emoji and quotes are left alone.
        let fine = "naïve e\u{301} 🚀 日本語 'quote' \"dq\" $x `y` \\ ❤\u{FE0F}"
        #expect(ClaudeCommand.sanitize(fine) == fine)
        #expect(ClaudeCommand.lineTitle("Fix\u{15}\u{15}login\u{2028}") == "Fix login")
        #expect(ClaudeCommand.tabTitle(Feature(id: 3, projectId: 1, title: "a\u{1B}b")) == "#3 a b")
    }

    @Test func promptIsOneLineAndNamesTheDefinitionOfDone() {
        let pr = Project(id: 1, name: "P", repoPath: "/r", doneKind: .pr)
        let text = ClaudeCommand.prompt(feature: feature, project: pr)
        #expect(!text.contains("\n"))
        #expect(text.hasPrefix("Implement Foreman feature #12 \"Add dark mode\" in this repo."))
        for needle in ["get_feature", "add_note", "question", "create_feature", "open a PR", "pr_url", "status review"] {
            #expect(text.contains(needle), "missing \(needle)")
        }
        var commit = pr
        commit.doneKind = .commit
        #expect(ClaudeCommand.prompt(feature: feature, project: commit).hasSuffix(
            "commit the work on its own branch, then one update_feature call with branch and status review."))
        commit.doneKind = .manual
        #expect(!ClaudeCommand.prompt(feature: feature, project: commit).contains("pr_url"))
    }

    @Test func commandStaysShortForHugeTitles() {
        let project = Project(id: 1, name: "P", repoPath: "/r", extraClaudeArgs: "--model opus")
        let long = Feature(id: 99999, projectId: 1, title: String(repeating: "very long title ", count: 200))
        let spec = ClaudeCommand.start(feature: long, project: project, sessionId: session, databasePath: "/db")
        #expect(spec.commandLine.utf8.count < 1500)
        #expect(spec.tabTitle.count <= ClaudeCommand.titleLimit + 7)
        #expect(spec.tabTitle.hasSuffix("…"))
    }

    @Test func resumeUsesWorktreeWhenItExists() throws {
        let temp = try TempStore()
        let repo = temp.dir.appendingPathComponent("repo").path
        let project = Project(id: 1, name: "P", repoPath: repo, extraClaudeArgs: "--model opus")
        let run = Run(id: 3, featureId: 12, sessionId: "abc-123", worktreeName: "feat-12-add-dark-mode", workingDirectory: repo)

        let missing = ClaudeCommand.resume(run: run, feature: feature, project: project, databasePath: "/db")
        #expect(missing.workingDirectory == repo)
        #expect(
            missing.commandLine
                == "env FOREMAN_FEATURE_ID=12 FOREMAN_SESSION_ID=abc-123 FOREMAN_DB=/db "
                + "claude --model opus --dangerously-skip-permissions --resume abc-123")
        #expect(missing.environment[ClaudeCommand.sessionIdKey] == "abc-123")
        #expect(missing.environment[ClaudeCommand.featureIdKey] == "12")
        #expect(missing.environment["FOREMAN_DB"] == "/db")
        #expect(missing.tabTitle == "#12 Add dark mode")

        let worktree = repo + "/.claude/worktrees/feat-12-add-dark-mode"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let present = ClaudeCommand.resume(run: run, feature: feature, project: project, databasePath: "/db")
        #expect(present.workingDirectory == worktree)

        var plain = project
        plain.extraClaudeArgs = ""
        var noWorktree = run
        noWorktree.worktreeName = nil
        let bare = ClaudeCommand.resume(run: noWorktree, feature: feature, project: plain, databasePath: "/db")
        #expect(
            bare.commandLine
                == "env FOREMAN_FEATURE_ID=12 FOREMAN_SESSION_ID=abc-123 FOREMAN_DB=/db "
                + "claude --dangerously-skip-permissions --resume abc-123")
        #expect(bare.workingDirectory == repo)
    }
}
