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

    /// A `"` or `\\` followed by a combining mark or variation selector is one `Character` that isn't equal to `"`,
    /// but AppleScript reads the scalars: they must still be escaped.
    @Test func literalEscapesPerScalarNotPerCharacter() {
        let quoteAcute = "a\"\u{301}b"
        #expect(quoteAcute.count == 3)  // `"` + U+0301 is one Character
        #expect(GhosttyScript.literal(quoteAcute) == "\"a\\\"\u{301}b\"")
        let slashVS16 = "a\\\u{FE0F}b"
        #expect(slashVS16.count == 3)
        #expect(GhosttyScript.literal(slashVS16) == "\"a\\\\\u{FE0F}b\"")
    }

    /// Compiles and runs `return <literal>` with osascript (no Ghostty involved) to prove the escaping round-trips.
    @Test(arguments: [
        "plain", "say \"hi\"", "back\\slash", "\\\"", "trailing\\", "line one\nline two", "tab\there", "naïve 🚀 日本語",
        "'single' $dollar `tick`", "", "\"\u{301} quote with a combining acute", "\\\u{FE0F} backslash with VS16",
        "end on a quote + mark \"\u{301}",
    ])
    func literalRoundTripsThroughAppleScript(value: String) async throws {
        let result = try await OSAScriptRunner().run("return " + GhosttyScript.literal(value))
        #expect(result.unicodeScalars.elementsEqual(value.unicodeScalars), "\(result.unicodeScalars.map { String($0.value, radix: 16) })")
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
        // The FOREMAN_* variables are on the command line (`env …`), never on the surface: they'd outlive claude.
        for target in [GhosttyScript.Target.frontWindow, .newWindow, .window(id: "w")] {
            #expect(!GhosttyScript.open(spec, target: target).contains("environment variables"))
        }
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
        let byTTY = GhosttyScript.focus(tty: "/dev/ttys011")
        #expect(byTTY.contains("focus (first terminal whose tty is \"/dev/ttys011\")"))
        #expect(byTTY.contains("number -1728"))
        #expect(byTTY.contains("activate"))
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

    /// A hung `gh` is stopped instead of stalling the PR refresh.
    @Test func stopsAfterTheTimeout() async throws {
        #expect(GitHubCLIStatusChecker.defaultTimeout == .seconds(20))
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ProcessTimedOut.self) {
            try await GitHubCLIStatusChecker.loginShell("sleep 30", timeout: .milliseconds(500))
        }
        #expect(clock.now - start < .seconds(10))
    }
}

@Suite struct ProcessRunnerTests {
    @Test func collectsOutputAndStatus() async throws {
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf out; printf err >&2; exit 4"],
            timeout: .seconds(10))
        #expect(output == ProcessOutput(status: 4, stdout: "out", stderr: "err"))
    }

    @Test func timeoutTerminatesTheProcess() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ProcessTimedOut.self) {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: .milliseconds(200))
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test func cancellingTheTaskStopsTheProcess() async throws {
        let task = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

/// osascript itself, with scripts that never talk to Ghostty.
@Suite struct OSAScriptRunnerTests {
    @Test func parsesErrorNumbersFromStderr() {
        #expect(OSAScriptRunner.parseError("0:5: execution error: Ghostty got an error: Not authorized to send Apple events to Ghostty. (-1743)\n")
                == ("Ghostty got an error: Not authorized to send Apple events to Ghostty.", -1743))
        #expect(OSAScriptRunner.parseError("8:8: syntax error: Expected string but found end of script. (-2741)")
                == ("Expected string but found end of script.", -2741))
        #expect(OSAScriptRunner.parseError("6:17: execution error: gone (no such thing) (-1728)") == ("gone (no such thing)", -1728))
        #expect(OSAScriptRunner.parseError("something odd\n") == ("something odd", 0))
        #expect(OSAScriptRunner.parseError("") == ("Unknown AppleScript error.", 0))
    }

    @Test func returnsTheResultAndMapsErrors() async throws {
        let runner = OSAScriptRunner()
        #expect(try await runner.run("return \"a\" & linefeed & \"b\"") == "a\nb")
        await #expect(throws: LaunchError.notAuthorized) { try await runner.run("error \"denied\" number -1743") }
        await #expect(throws: LaunchError.script(message: "No Ghostty terminal has id X.", code: -1728)) {
            try await runner.run("error \"No Ghostty terminal has id X.\" number -1728")
        }
        await #expect(throws: LaunchError.script(message: "Expected string but found end of script.", code: -2741)) {
            try await runner.run("return \"unterminated")
        }
    }

    @Test func timesOut() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: LaunchError.script(message: "timed out", code: -1712)) {
            try await OSAScriptRunner(timeout: .milliseconds(300)).run("delay 30")
        }
        #expect(clock.now - start < .seconds(5))
        #expect(OSAScriptRunner().timeout == .seconds(30))
    }

    /// The main actor keeps running while a script does.
    ///
    /// Counts main-actor turns until the script finishes, not within a fixed time: other `@MainActor` tests running
    /// in parallel share the main actor, so a wall-clock tick count is flaky. A runner that blocked the main actor
    /// would finish before the first turn.
    @MainActor @Test func doesNotBlockTheMainActor() async throws {
        var finished = false
        let script = Task {
            let result = try await OSAScriptRunner().run("delay 0.5\nreturn \"done\"")
            finished = true
            return result
        }
        var ticks = 0
        while !finished, ticks < 1000 {
            try await Task.sleep(for: .milliseconds(10))
            ticks += 1
        }
        #expect(ticks > 1)
        #expect(try await script.value == "done")
    }
}

extension ProcessRunnerTests {
    /// Stdin reaches the process byte for byte (arguments would be decomposed to NFD by `Process`).
    @Test func stdinIsPassedUnchanged() async throws {
        let text = "na\u{EF}ve \"\u{301} 🚀\n"
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], stdin: Data(text.utf8), timeout: .seconds(10))
        #expect(Array(output.stdout.utf8) == Array(text.utf8))
        // A process that never reads its stdin doesn't hurt us.
        let ignored = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], stdin: Data(count: 1 << 20),
            timeout: .seconds(10))
        #expect(ignored.status == 0)
    }
}
