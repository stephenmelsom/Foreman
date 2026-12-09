import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

@Suite struct GhosttyScriptTests {
    let spec = LaunchSpec(
        featureId: 12, tabTitle: "#12 Say \"hi\"", workingDirectory: "/Users/me/My Repo",
        commandLine: "claude -n 'foreman #12 Say \"hi\"' 'C:\\path'",
        environment: ["FOREMAN_SESSION_ID": "s", "FOREMAN_FEATURE_ID": "12", "FOREMAN_DB": "/db"])

    @Test func literalEscapesBackslashesAndQuotes() {
        #expect(GhosttyScript.literal("plain") == "\"plain\"")
        #expect(GhosttyScript.literal("say \"hi\"") == "\"say \\\"hi\\\"\"")
        #expect(GhosttyScript.literal("a\\b") == "\"a\\\\b\"")
        #expect(GhosttyScript.literal("\\\"") == "\"\\\\\\\"\"")
        #expect(GhosttyScript.literal("é 🚀\n") == "\"é 🚀\n\"")
    }

    /// Compiles and runs `return <literal>` with NSAppleScript (no Ghostty involved) to prove the escaping round-trips.
    @Test(arguments: [
        "plain", "say \"hi\"", "back\\slash", "\\\"", "trailing\\", "line one\nline two", "tab\there", "naïve 🚀 日本語",
        "'single' $dollar `tick`", "",
    ])
    func literalRoundTripsThroughAppleScript(value: String) async throws {
        let result = try await AppleScriptExecutor.shared.run("return " + GhosttyScript.literal(value))
        #expect(result == value)
    }

    @Test func environmentListIsSortedKeyValueLiterals() {
        #expect(
            GhosttyScript.environmentList(["B": "2", "A": "x=\"y\""]) == "{\"A=x=\\\"y\\\"\", \"B=2\"}")
        #expect(GhosttyScript.environmentList([:]) == "{}")
    }

    @Test func openInFrontWindow() {
        let script = GhosttyScript.open(spec, target: .frontWindow)
        #expect(
            script == """
                tell application id "com.mitchellh.ghostty"
                    set cfg to new surface configuration
                    set initial working directory of cfg to "/Users/me/My Repo"
                    set initial input of cfg to "claude -n 'foreman #12 Say \\"hi\\"' 'C:\\\\path'" & linefeed
                    set environment variables of cfg to {"FOREMAN_DB=/db", "FOREMAN_FEATURE_ID=12", "FOREMAN_SESSION_ID=s"}
                    if (count of windows) is 0 then
                        set w to new window with configuration cfg
                        set t to selected tab of w
                    else
                        set w to front window
                        set t to new tab in w with configuration cfg
                    end if
                    set name override of t to "#12 Say \\"hi\\""
                    return (id of w) & linefeed & (id of focused terminal of t)
                end tell
                """)
        #expect(!script.contains("command of cfg"))
    }

    @Test func openInNewWindowAndInAGivenWindow() {
        let fresh = GhosttyScript.open(spec, target: .newWindow)
        #expect(fresh.contains("    set w to new window with configuration cfg\n    set t to selected tab of w\n"))
        #expect(!fresh.contains("front window"))

        let inWindow = GhosttyScript.open(spec, target: .window(id: "tab-group-1\"x"))
        #expect(inWindow.contains("if exists (first window whose id is \"tab-group-1\\\"x\") then"))
        #expect(inWindow.contains("set w to first window whose id is \"tab-group-1\\\"x\""))
        // Falls back to the front window (or a new one) if that window closed.
        #expect(inWindow.contains("set w to front window"))
    }

    @Test func focusAndListScripts() {
        let focus = GhosttyScript.focus(terminalId: "ABC-1")
        #expect(focus.contains("focus (first terminal whose id is \"ABC-1\")"))
        #expect(focus.contains("number -1728"))
        #expect(focus.contains("activate"))
        #expect(GhosttyScript.liveTerminalIds.contains("set ids to id of terminals"))
    }

    @Test func parsing() throws {
        let (window, terminal) = try GhosttyScript.parseOpenResult("tab-group-74a1\nB1E2-34D6\n")
        #expect(window == "tab-group-74a1")
        #expect(terminal == "B1E2-34D6")
        #expect(throws: LaunchError.self) { try GhosttyScript.parseOpenResult("only-one") }
        #expect(GhosttyScript.parseIds("A\nB\n\nC") == ["A", "B", "C"])
        #expect(GhosttyScript.parseIds("").isEmpty)
    }

    @Test func errorCodes() {
        #expect(LaunchError.from(code: -1743, message: "x") == .notAuthorized)
        #expect(LaunchError.from(code: -10814, message: "x") == .ghosttyNotInstalled)
        #expect(LaunchError.from(code: -1728, message: "gone") == .script(message: "gone", code: -1728))
    }
}

/// Records scripts and replies like Ghostty would.
final class ScriptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _scripts: [String] = []
    var scripts: [String] { lock.withLock { _scripts } }
    func append(_ script: String) -> Int {
        lock.withLock {
            _scripts.append(script)
            return _scripts.count
        }
    }
}

@Suite struct GhosttyLauncherTests {
    func spec(_ id: Int64) -> LaunchSpec {
        LaunchSpec(featureId: id, tabTitle: "#\(id)", workingDirectory: "/r", commandLine: "echo \(id)", environment: [:])
    }

    @Test func newWindowPutsTheRestInThatWindow() async throws {
        let log = ScriptLog()
        let launcher = GhosttyLauncher(spacing: .zero) { script throws(LaunchError) in
            let n = log.append(script)
            return "win-A\nterm-\(n)"
        }
        let launched = try await launcher.open([spec(1), spec(2), spec(3)], newWindow: true)
        #expect(launched == [.init(featureId: 1, terminalId: "term-1"), .init(featureId: 2, terminalId: "term-2"),
                             .init(featureId: 3, terminalId: "term-3")])
        let scripts = log.scripts
        #expect(scripts[0] == GhosttyScript.open(spec(1), target: .newWindow))
        #expect(scripts[1] == GhosttyScript.open(spec(2), target: .window(id: "win-A")))
        #expect(scripts[2] == GhosttyScript.open(spec(3), target: .window(id: "win-A")))
    }

    @Test func withoutNewWindowEveryTabGoesToTheFrontWindow() async throws {
        let log = ScriptLog()
        let launcher = GhosttyLauncher(spacing: .zero) { script throws(LaunchError) in
            "win-\(log.append(script))\nterm"
        }
        _ = try await launcher.open([spec(1), spec(2)], newWindow: false)
        #expect(log.scripts == [GhosttyScript.open(spec(1), target: .frontWindow), GhosttyScript.open(spec(2), target: .frontWindow)])
    }

    @Test func failures() async throws {
        let denied = GhosttyLauncher(spacing: .zero) { _ throws(LaunchError) in throw .notAuthorized }
        await #expect(throws: LaunchError.notAuthorized) { try await denied.open([spec(1)], newWindow: false) }

        let log = ScriptLog()
        let flaky = GhosttyLauncher(spacing: .zero) { script throws(LaunchError) in
            let n = log.append(script)
            if n == 2 { throw .script(message: "boom", code: -1) }
            return "w\nterm-\(n)"
        }
        await #expect(
            throws: PartialLaunchFailure(launched: [.init(featureId: 1, terminalId: "term-1")], error: .script(message: "boom", code: -1))
        ) { try await flaky.open([spec(1), spec(2), spec(3)], newWindow: true) }
        #expect(log.scripts.count == 2)

        let missing = GhosttyLauncher(spacing: .zero, runScript: { _ throws(LaunchError) in "" }, isInstalled: { false })
        await #expect(throws: LaunchError.ghosttyNotInstalled) { try await missing.open([spec(1)], newWindow: false) }
        #expect(try await missing.liveTerminalIds().isEmpty)
    }

    @Test func liveIdsAreEmptyWhenGhosttyIsntRunning() async throws {
        let log = ScriptLog()
        let stopped = GhosttyLauncher(
            spacing: .zero, runScript: { script throws(LaunchError) in _ = log.append(script); return "A" }, isRunning: { false })
        #expect(try await stopped.liveTerminalIds().isEmpty)
        #expect(log.scripts.isEmpty)

        let running = GhosttyLauncher(spacing: .zero, runScript: { _ throws(LaunchError) in "A\nB" })
        #expect(try await running.liveTerminalIds() == ["A", "B"])
    }
}

@Suite struct GitHubCLIStatusCheckerTests {
    @Test func commandAndParsing() async throws {
        #expect(GitHubCLIStatusChecker.commandLine(prUrl: "https://github.com/o/r/pull/1")
                == "gh pr view 'https://github.com/o/r/pull/1' --json state")
        #expect(GitHubCLIStatusChecker.commandLine(prUrl: "x'; rm -rf ~") == "gh pr view 'x'\\''; rm -rf ~' --json state")

        let commands = ScriptLog()
        for (json, state) in [("{\"state\":\"OPEN\"}", PRState.open), ("{\"state\":\"MERGED\"}", .merged),
                              ("motd line\n{\"state\": \"CLOSED\"}\n", .closed)] {
            let checker = GitHubCLIStatusChecker { command in
                _ = commands.append(command)
                return ProcessOutput(status: 0, stdout: json, stderr: "")
            }
            #expect(try await checker.state(of: "https://github.com/o/r/pull/1") == state)
        }
        #expect(commands.scripts.allSatisfy { $0 == "gh pr view 'https://github.com/o/r/pull/1' --json state" })

        let failing = GitHubCLIStatusChecker { _ in ProcessOutput(status: 1, stdout: "", stderr: "no pull requests found\n") }
        await #expect(throws: PRCheckError.ghFailed(url: "u", status: 1, message: "no pull requests found\n")) {
            try await failing.state(of: "u")
        }
        let garbage = GitHubCLIStatusChecker { _ in ProcessOutput(status: 0, stdout: "{\"state\":\"DRAFTY\"}", stderr: "") }
        await #expect(throws: PRCheckError.self) { try await garbage.state(of: "u") }
    }
}

@Suite struct LoginShellTests {
    @Test func capturesStatusAndBothStreams() async throws {
        let output = try await GitHubCLIStatusChecker.loginShell("printf 'out-marker'; printf 'err-marker' >&2; exit 3")
        #expect(output.status == 3)
        #expect(output.stdout.hasSuffix("out-marker"))
        #expect(output.stderr.contains("err-marker"))
    }
}
