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
                == "claude --dangerously-skip-permissions --session-id 0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 "
                + "-n 'foreman #12 Add dark mode' --worktree feat-12-add-dark-mode "
                + "--model opus --append-system-prompt \"be brief\" " + ClaudeCommand.shellQuote(prompt))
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
            "claude --dangerously-skip-permissions --session-id 0f8e2c1a-9b3d-4e5f-a6b7-c8d9e0f1a2b3 -n 'foreman #7 Fix '\\''quotes'\\'' & $vars now' 'Implement"))
        #expect(spec.tabTitle == "#7 Fix 'quotes' & $vars now")
        #expect(!spec.commandLine.contains("\n"))
        // The shell sees exactly the words we meant.
        let words = try zsh("for a in " + spec.commandLine.dropFirst("claude ".count) + "; do printf '%s\\n' \"$a\"; done")
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(words.count == 6)
        #expect(words[4] == "foreman #7 Fix 'quotes' & $vars now")
        #expect(words[5] == ClaudeCommand.prompt(feature: tricky, project: project))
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
        #expect(missing.commandLine == "claude --dangerously-skip-permissions --resume abc-123 --model opus")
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
        #expect(bare.commandLine == "claude --dangerously-skip-permissions --resume abc-123")
        #expect(bare.workingDirectory == repo)
    }
}
