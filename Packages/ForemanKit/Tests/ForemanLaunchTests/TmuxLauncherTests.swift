import Foundation
import Testing
@testable import ForemanLaunch
import ForemanStore

/// Records the tabs `TmuxLauncher` asks for. Never drives Ghostty: its "tabs" attach to nothing.
actor FakeViewer: TerminalViewer {
    private(set) var opened: [LaunchSpec] = []
    private(set) var openCalls: [(count: Int, newWindow: Bool)] = []
    private(set) var focused: [String] = []
    /// The ttys `focus(tty:)` raised, in order.
    private(set) var focusedTTYs: [String] = []
    private(set) var activations = 0
    private var counter = 0
    /// Tab ids `focus` fails for, as if the user closed them.
    var closedTabs: Set<String> = []

    /// Ttys `focus(tty:)` fails for, as if no tab ran on them.
    var unknownTTYs: Set<String> = []

    func close(_ tab: String) { closedTabs.insert(tab) }
    func forget(tty: String) { unknownTTYs.insert(tty) }

    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        openCalls.append((specs.count, newWindow))
        opened += specs
        return specs.map { spec in
            counter += 1
            return LaunchedTerminal(featureId: spec.featureId, terminalId: "tab-\(counter)")
        }
    }

    func focus(terminalId: String) async throws {
        if closedTabs.contains(terminalId) { throw LaunchError.script(message: "no such terminal", code: -1728) }
        focused.append(terminalId)
    }

    func focus(tty: String) async throws {
        if unknownTTYs.contains(tty) { throw LaunchError.script(message: "no such terminal", code: -1728) }
        focusedTTYs.append(tty)
    }

    func activate() async throws { activations += 1 }
}

/// A real tmux server on a throwaway socket (`foreman-test-<uuid>`) and a temp support directory, both removed when
/// the value goes away. Sessions run `zsh -f` (no rc files), so the tests don't depend on the user's shell setup.
final class TmuxSandbox {
    static let executable = TmuxLocator.find()
    let socket = "foreman-test-\(UUID().uuidString.prefix(8))"
    let dir: URL
    let viewer = FakeViewer()
    let launcher: TmuxLauncher

    /// - Parameter environment: tmux's environment, if not the test process's.
    init(tabPerSession: Bool = false, environment: [String: String]? = nil) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tmux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        launcher = TmuxLauncher(
            executable: Self.executable, socketName: socket, supportDirectory: dir.appendingPathComponent("support"),
            viewer: viewer, shell: "/bin/zsh", shellOptions: ["-f"], tabPerSession: { tabPerSession },
            environment: environment)
    }

    /// The test process's environment in the C locale, like an app opened from the Finder, which gets no `LANG`.
    static var cLocaleEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LC_") && $0.key != "LANG" }
        environment["LC_ALL"] = "C"
        return environment
    }

    deinit {
        if let executable = Self.executable {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["-L", socket, "kill-server"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: dir)
    }

    /// A spec for feature `id` that runs `command` (a shell line) in `directory` (default: the sandbox).
    func spec(_ id: Int64, _ command: String, directory: String? = nil) -> LaunchSpec {
        LaunchSpec(
            featureId: id, tabTitle: "#\(id) Test", workingDirectory: directory ?? dir.path, commandLine: command,
            environment: [:])
    }

    /// Runs tmux on the sandbox's socket and returns stdout.
    @discardableResult
    func tmux(_ arguments: String...) async throws -> String {
        let output = try await ProcessRunner.run(
            executable: try #require(Self.executable), arguments: ["-L", socket] + arguments, timeout: .seconds(10))
        return output.stdout
    }

    /// A tmux client attached to `session`, in a pseudo-terminal `script` makes (a viewer tab without Ghostty). It
    /// detaches when the server is killed; terminate it sooner if the test ends early.
    func attachClient(session: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", try #require(Self.executable).path, "-L", socket, "attach-session", "-t", "=\(session)"]
        process.standardInput = Pipe()  // Kept open: on end of input `script` would quit.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Polls `condition` every 20 ms for up to 5 s.
    func eventually(_ what: Comment, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<250 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("never happened: \(what)")
    }
}

/// One at a time: each starts a tmux server and a few processes, and a burst of them starves timing-sensitive tests
/// elsewhere.
@Suite(.enabled(if: TmuxSandbox.executable != nil, "needs tmux"), .serialized)
struct TmuxLauncherTests {
    @Test func executeStartsADetachedSessionThatIsLiveAndOpensNoTab() async throws {
        let box = try TmuxSandbox()
        let launched = try await box.launcher.open([box.spec(7, "cat"), box.spec(8, "cat")], newWindow: true)

        #expect(launched == [
            LaunchedTerminal(featureId: 7, terminalId: "foreman-7"),
            LaunchedTerminal(featureId: 8, terminalId: "foreman-8"),
        ])
        let poll = try await box.launcher.poll(candidates: ["foreman-7", "foreman-8"])
        #expect(poll.live == ["foreman-7", "foreman-8"])
        #expect(poll.exits.isEmpty)
        #expect(await box.viewer.opened.isEmpty, "Execute opens no tab by default")
        #expect(try await box.tmux("list-clients").isEmpty, "nothing is attached: the sessions run detached")
        #expect(try await box.tmux("display", "-p", "-t", "=foreman-7:", "#{@foreman_title}") == "#7 Test\n")
        let config = try String(contentsOf: box.dir.appendingPathComponent("support/tmux.conf"), encoding: .utf8)
        #expect(config == TmuxConfig.text)
        #expect(try await box.tmux("show", "-gv", "remain-on-exit") == "on\n", "the server read Foreman's config")
        #expect(try await box.tmux("show", "-sv", "extended-keys") == "on\n")
        try await box.eventually("launch scripts delete themselves") {
            try FileManager.default.contentsOfDirectory(atPath: box.dir.appendingPathComponent("support/launch").path).isEmpty
        }
    }

    @Test func runsTheCommandLineInItsDirectoryWithItsEnvironment() async throws {
        let box = try TmuxSandbox()
        let work = box.dir.appendingPathComponent("it's a dir")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let line = "env FOREMAN_FEATURE_ID=9 'GREETING=Café ✓' zsh -f -c 'pwd; echo \"id=$FOREMAN_FEATURE_ID $GREETING\"; exec cat'"
        _ = try await box.launcher.open([box.spec(9, line, directory: work.path)], newWindow: false)

        try await box.eventually("the command printed its directory and environment") {
            let output = try await box.launcher.recentOutput(terminalId: "foreman-9", lines: 10)
            return output.contains(work.path) && output.contains("id=9 Café ✓")
        }
        #expect(try await box.launcher.poll(candidates: []).live == ["foreman-9"], "exec cat keeps it running")
    }

    @Test func anExitIsSeenWithinOnePollWithItsStatus() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open(
            [box.spec(1, "zsh -f -c 'sleep 0.2; exit 3'"), box.spec(2, "zsh -f -c 'kill -9 $$'"), box.spec(3, "cat")],
            newWindow: false)

        try await box.eventually("both commands ended") {
            try await box.launcher.poll(candidates: []).exits.count == 2
        }
        let poll = try await box.launcher.poll(candidates: ["foreman-1", "foreman-2", "foreman-3"])
        #expect(poll.live == ["foreman-3"])
        #expect(poll.exits["foreman-1"] == TerminalExit(status: 3))
        #expect(poll.exits["foreman-1"]?.summary == "claude exited with status 3")
        #expect(poll.exits["foreman-2"]?.signal != nil)
        #expect(poll.exits["foreman-2"]?.isSuccess == false)
        // The dead pane stays (remain-on-exit), so its last screen can still be read and focused.
        #expect(try await box.tmux("has-session", "-t", "=foreman-1").isEmpty)
    }

    @Test func executingAgainReplacesADeadSessionButNotALiveOne() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open([box.spec(4, "zsh -f -c 'echo first; exit 0'")], newWindow: false)
        try await box.eventually("the first run ended") {
            try await box.launcher.poll(candidates: []).exits["foreman-4"] == TerminalExit(status: 0)
        }

        _ = try await box.launcher.open([box.spec(4, "zsh -f -c 'echo second; exec cat'")], newWindow: false)
        try await box.eventually("the second run is live and shows its own output") {
            let output = try await box.launcher.recentOutput(terminalId: "foreman-4", lines: 20)
            return output.contains("second")
        }
        #expect(try await !box.launcher.recentOutput(terminalId: "foreman-4", lines: 20).contains("first"))
        #expect(try await box.launcher.poll(candidates: []).live == ["foreman-4"])

        await #expect(throws: LaunchError.tmux(message: "session foreman-4 is already running.")) {
            try await box.launcher.open([box.spec(4, "cat")], newWindow: false)
        }
        // A later spec failing reports the ones that started before it.
        await #expect(throws: PartialLaunchFailure(
            launched: [LaunchedTerminal(featureId: 5, terminalId: "foreman-5")],
            error: .tmux(message: "session foreman-4 is already running."))
        ) {
            try await box.launcher.open([box.spec(5, "cat"), box.spec(4, "cat")], newWindow: false)
        }
    }

    /// Regression: in the C locale tmux printed the `list-panes` field separators (tabs) as `_`, so every session
    /// looked ended, and Execute ran into tmux's "duplicate session" instead of seeing the live one.
    @Test func seesSessionsWhenTheAppHasNoUTF8Locale() async throws {
        let box = try TmuxSandbox(environment: TmuxSandbox.cLocaleEnvironment)
        _ = try await box.launcher.open(
            [box.spec(1, "cat"), box.spec(2, "zsh -f -c 'exit 3'")], newWindow: false)

        try await box.eventually("the second command ended") {
            try await box.launcher.poll(candidates: []).exits["foreman-2"] == TerminalExit(status: 3)
        }
        #expect(try await box.launcher.poll(candidates: []).live == ["foreman-1"])
        await #expect(throws: LaunchError.tmux(message: "session foreman-1 is already running.")) {
            try await box.launcher.open([box.spec(1, "cat")], newWindow: false)
        }
    }

    @Test func sendTypesTextAndRecentOutputReadsTheScreen() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open([box.spec(6, "cat")], newWindow: false)
        try await box.eventually("cat is running") {
            try await box.tmux("display", "-p", "-t", "=foreman-6:", "#{pane_current_command}") == "cat\n"
        }

        try await box.launcher.send(text: "hello it's Café ✓ $HOME `x`", to: "foreman-6")
        try await box.launcher.send(text: "line one\nline two", to: "foreman-6", pressEnter: true)
        try await box.launcher.send(text: "no return", to: "foreman-6", pressEnter: false)

        // The tty echoes what was typed and cat prints each line it reads, so each sent line shows twice (the two
        // copies of the multi-line paste may interleave), and the unsubmitted text only once, at the bottom.
        try await box.eventually("cat echoed every line back") {
            let output = try await box.launcher.recentOutput(terminalId: "foreman-6", lines: 50)
            return output.components(separatedBy: "hello it's Café ✓ $HOME `x`").count == 3
                && output.components(separatedBy: "line one").count == 3
                && output.components(separatedBy: "line two").count == 3
                && output.hasSuffix("\nno return")
        }

        // Only the last lines, trailing blank lines dropped.
        let lastOne = try await box.launcher.recentOutput(terminalId: "foreman-6", lines: 1)
        #expect(lastOne == "no return")
        await #expect(throws: LaunchError.self) {
            try await box.launcher.recentOutput(terminalId: "foreman-99", lines: 5)
        }
    }

    @Test func focusOpensOneViewerTabThenRaisesIt() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open([box.spec(1, "cat"), box.spec(2, "cat")], newWindow: false)

        try await box.launcher.focus(terminalId: "foreman-2")
        let opened = await box.viewer.opened
        #expect(opened.count == 1)
        let attach = try #require(opened.first)
        #expect(attach.tabTitle.isEmpty, "tmux's set-titles names the viewer tab")
        let words = try shellWords(attach.commandLine)
        #expect(words == ["exec", TmuxSandbox.executable!.path, "-L", box.socket, "attach-session", "-t", "=foreman-2"])

        await #expect(throws: LaunchError.tmux(message: "session foreman-9 no longer exists.")) {
            try await box.launcher.focus(terminalId: "foreman-9")
        }
    }

    /// Regression: a viewer tab opened by an earlier Foreman (before a restart) has no tab id this process knows, so
    /// Focus switched it to the session but only activated Ghostty, leaving another tab in front. It now finds the
    /// tab by the client's tty.
    @Test func focusRaisesAViewerItDidNotOpenByItsTTY() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open([box.spec(1, "cat"), box.spec(2, "cat")], newWindow: false)
        let client = try box.attachClient(session: "foreman-1")
        defer { client.terminate() }
        var tty = ""
        try await box.eventually("the client attached") {
            tty = try await box.tmux("list-clients", "-F", "#{client_tty}").trimmingCharacters(in: .whitespacesAndNewlines)
            return !tty.isEmpty
        }

        try await box.launcher.focus(terminalId: "foreman-2")
        #expect(try await box.tmux("list-clients", "-F", "#{client_session}") == "foreman-2\n", "the viewer switched")
        #expect(await box.viewer.focusedTTYs == [tty])
        #expect(await box.viewer.opened.isEmpty, "no second viewer tab")

        try await box.launcher.focus(terminalId: "foreman-2")
        #expect(await box.viewer.focusedTTYs == [tty, tty], "already showing it: just raised")

        // No tab on that tty (another terminal app attached it): Ghostty still comes forward.
        await box.viewer.forget(tty: tty)
        try await box.launcher.focus(terminalId: "foreman-1")
        #expect(await box.viewer.activations == 1)
    }

    @Test func tabPerSessionOpensATabPerExecutedSession() async throws {
        let box = try TmuxSandbox(tabPerSession: true)
        _ = try await box.launcher.open([box.spec(1, "cat"), box.spec(2, "cat")], newWindow: true)
        let opened = await box.viewer.opened
        #expect(try opened.map { try shellWords($0.commandLine).last } == ["=foreman-1", "=foreman-2"])
        #expect(await box.viewer.openCalls.map(\.newWindow) == [true])
    }

    @Test func closeKillsLiveAndDeadSessionsAndIgnoresGoneOnes() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open(
            [box.spec(1, "cat"), box.spec(2, "zsh -f -c 'exit 0'"), box.spec(3, "cat")], newWindow: false)
        try await box.eventually("the second command ended") {
            try await box.launcher.poll(candidates: []).exits["foreman-2"] == TerminalExit(status: 0)
        }

        try await box.launcher.close(terminalId: "foreman-1")
        try await box.launcher.close(terminalId: "foreman-2")

        let poll = try await box.launcher.poll(candidates: [])
        #expect(poll.live == ["foreman-3"])
        #expect(poll.exits.isEmpty, "the dead pane is gone too")
        #expect(try await box.tmux("list-sessions", "-F", "#{session_name}") == "foreman-3\n")
        try await box.launcher.close(terminalId: "foreman-1")  // Already gone.
        try await box.launcher.close(terminalId: "foreman-3")
        try await box.launcher.close(terminalId: "foreman-3")  // No server left.
        #expect(try await box.launcher.poll(candidates: []) == TerminalPoll(live: []))
    }

    @Test func closingTheSessionTheViewerShowsMovesItToAnother() async throws {
        let box = try TmuxSandbox()
        _ = try await box.launcher.open([box.spec(1, "cat"), box.spec(2, "cat")], newWindow: false)
        let client = try box.attachClient(session: "foreman-1")
        defer { client.terminate() }
        try await box.eventually("the client attached") {
            try await box.tmux("list-clients", "-F", "#{client_session}") == "foreman-1\n"
        }

        try await box.launcher.close(terminalId: "foreman-1")

        try await box.eventually("the viewer moved on") {
            try await box.tmux("list-clients", "-F", "#{client_session}") == "foreman-2\n"
        }
    }

    @Test func withTabPerSessionClosingDetachesTheSessionsOwnTab() async throws {
        let box = try TmuxSandbox(tabPerSession: true)
        _ = try await box.launcher.open([box.spec(1, "cat"), box.spec(2, "cat")], newWindow: false)
        let client = try box.attachClient(session: "foreman-1")
        defer { client.terminate() }
        try await box.eventually("the client attached") {
            try await box.tmux("list-clients", "-F", "#{client_session}") == "foreman-1\n"
        }

        try await box.launcher.close(terminalId: "foreman-1")

        try await box.eventually("its tab detached rather than showing foreman-2") {
            try await box.tmux("list-clients").isEmpty
        }
        #expect(try await box.launcher.poll(candidates: []).live == ["foreman-2"])
    }

    @Test func withoutTmuxExecuteFailsClearlyAndNothingIsLive() async throws {
        let viewer = FakeViewer()
        let launcher = TmuxLauncher(
            executable: nil, supportDirectory: FileManager.default.temporaryDirectory, viewer: viewer)
        let spec = LaunchSpec(featureId: 1, tabTitle: "x", workingDirectory: "/", commandLine: "cat", environment: [:])
        await #expect(throws: LaunchError.tmuxNotInstalled) { try await launcher.open([spec], newWindow: false) }
        #expect(try await launcher.poll(candidates: ["foreman-1"]) == TerminalPoll(live: []))
        try await launcher.close(terminalId: "foreman-1")
        #expect(LaunchError.tmuxNotInstalled.errorDescription?.contains("brew install tmux") == true)
    }
}

/// The parts of `TmuxLauncher` that don't need a server.
struct TmuxLogicTests {
    typealias Client = TmuxLauncher.Client

    @Test func focusRaisesSwitchesOrOpens() {
        let clients = [
            Client(name: "/dev/ttys001", session: "foreman-1", activity: 100, tty: "/dev/ttys001"),
            Client(name: "/dev/ttys002", session: "foreman-2", activity: 200, tty: "/dev/ttys002"),
        ]
        #expect(
            TmuxLauncher.focusAction(session: "foreman-1", clients: clients, tabPerSession: false) == .raise(clients[0]))
        #expect(
            TmuxLauncher.focusAction(session: "foreman-3", clients: clients, tabPerSession: false)
                == .switchClient(clients[1]), "the most recently used client follows the selection")
        #expect(TmuxLauncher.focusAction(session: "foreman-3", clients: [], tabPerSession: false) == .openTab)
        #expect(
            TmuxLauncher.focusAction(session: "foreman-3", clients: clients, tabPerSession: true) == .openTab,
            "with a tab per session, another session's tab isn't taken over")
        #expect(
            TmuxLauncher.focusAction(session: "foreman-2", clients: clients, tabPerSession: true) == .raise(clients[1]))
    }

    @Test func parsesClients() {
        let text = "/dev/ttys011\tforeman-19\t1796865443\t/dev/ttys011\nbad line\n"
        #expect(TmuxLauncher.parseClients(text) == [
            Client(name: "/dev/ttys011", session: "foreman-19", activity: 1_796_865_443, tty: "/dev/ttys011")
        ])
    }

    @Test func parsesPanes() {
        let text = """
            foreman-1\t0\t\t
            foreman-2\t1\t3\t
            foreman-3\t1\t\tkill
            foreman-4\t1\t0\t
            foreman-4\t0\t\t
            mine\t0\t\t

            """
        let panes = TmuxLauncher.parsePanes(text)
        #expect(panes == [
            "foreman-1": .init(isLive: true, exit: nil),
            "foreman-2": .init(isLive: false, exit: TerminalExit(status: 3)),
            "foreman-3": .init(isLive: false, exit: TerminalExit(signal: "kill")),
            "foreman-4": .init(isLive: true, exit: nil),
        ])
    }

    @Test func lastLinesDropsTrailingBlanks() {
        #expect(TmuxLauncher.lastLines("a\nb  \nc\n\n\n", 2) == "b\nc")
        #expect(TmuxLauncher.lastLines("\n\n", 5) == "")
        #expect(TmuxLauncher.lastLines("one", 5) == "one")
    }

    @Test func launchScriptRemovesItselfChangesDirectoryAndExecs() throws {
        let spec = LaunchSpec(
            featureId: 3, tabTitle: "t", workingDirectory: "/tmp/it's here", commandLine: "env A=1 claude 'x'",
            environment: [:])
        let script = TmuxLauncher.launchScript(path: "/s/foreman-3.sh", spec: spec, session: "foreman-3")
        let lines = script.split(separator: "\n").map(String.init)
        #expect(lines.dropFirst() == ["rm -f -- '/s/foreman-3.sh'", "cd -- '/tmp/it'\\''s here' || exit 1", "exec env A=1 claude 'x'"])
    }

    @Test func sessionIds() {
        #expect(TmuxLauncher.sessionName(featureId: 12) == "foreman-12")
        #expect(TmuxLauncher.isSessionId("foreman-12"))
        #expect(!TmuxLauncher.isSessionId("47B79DC4-769D-4140-B6E6-2F81DFD6652A"))
    }

    @Test func eachDatabaseGetsItsOwnSocket() {
        #expect(TmuxLauncher.socketName(databasePath: "/a/foreman.db", defaultPath: "/a/foreman.db") == "foreman")
        let other = TmuxLauncher.socketName(databasePath: "/tmp/dev.db", defaultPath: "/a/foreman.db")
        #expect(other.wholeMatch(of: /foreman-[0-9a-f]{8}/) != nil)
        #expect(other == TmuxLauncher.socketName(databasePath: "/tmp/dev.db", defaultPath: "/x"), "stable")
        #expect(other != TmuxLauncher.socketName(databasePath: "/tmp/dev2.db", defaultPath: "/x"))
    }

    @Test func locatorSearchesPathThenPackageManagerDirectories() {
        #expect(TmuxLocator.find(path: "/usr/bin:/a/bin", isExecutable: { $0 == "/a/bin/tmux" })?.path == "/a/bin/tmux")
        #expect(
            TmuxLocator.find(path: "/usr/bin:/bin", isExecutable: { $0 == "/opt/homebrew/bin/tmux" })?.path
                == "/opt/homebrew/bin/tmux", "a GUI app's PATH lacks Homebrew")
        #expect(TmuxLocator.find(path: nil, isExecutable: { _ in false }) == nil)
    }

    @Test func launcherKindDefaultsToTmuxWhenInstalled() {
        #expect(LauncherKind.resolve(stored: nil, tmuxInstalled: true) == .tmux)
        #expect(LauncherKind.resolve(stored: nil, tmuxInstalled: false) == .ghostty)
        #expect(LauncherKind.resolve(stored: "ghostty", tmuxInstalled: true) == .ghostty)
        #expect(LauncherKind.resolve(stored: "tmux", tmuxInstalled: false) == .tmux, "an explicit choice stands")
        #expect(LauncherKind.resolve(stored: "bogus", tmuxInstalled: true) == .tmux)
    }

    @Test func untitledGhosttyTabsKeepTheirTerminalTitle() {
        let spec = LaunchSpec(featureId: 0, tabTitle: "", workingDirectory: "/", commandLine: "x", environment: [:])
        #expect(!GhosttyScript.open(spec, target: .frontWindow).contains("name override"))
    }
}

/// `RoutingLauncher` with two fakes: new sessions follow the setting, existing ones their own launcher.
@Suite struct RoutingLauncherTests {
    final class Kind: @unchecked Sendable {
        var value: LauncherKind = .tmux
    }

    let tmux = FakeLauncher()
    let ghostty = FakeLauncher()
    let kind = Kind()

    var router: RoutingLauncher { RoutingLauncher(tmux: tmux, ghostty: ghostty, kind: { [kind] in kind.value }) }

    func spec(_ id: Int64) -> LaunchSpec {
        LaunchSpec(featureId: id, tabTitle: "t", workingDirectory: "/", commandLine: "x", environment: [:])
    }

    @Test func newSessionsFollowTheSetting() async throws {
        _ = try await router.open([spec(1)], newWindow: false)
        kind.value = .ghostty
        _ = try await router.open([spec(2), spec(3)], newWindow: true)
        #expect(await tmux.openCalls.map(\.specs.count) == [1])
        #expect(await ghostty.openCalls.map(\.specs.count) == [2])
        #expect(await ghostty.openCalls.first?.newWindow == true)
    }

    @Test func existingSessionsGoToTheirOwnLauncher() async throws {
        _ = try await ghostty.open([spec(1)], newWindow: false)  // term-1, from before the switch
        try await router.focus(terminalId: "term-1")
        #expect(await ghostty.focused == ["term-1"])
        await #expect(throws: LaunchError.unsupported("Reading a session's output")) {
            try await router.recentOutput(terminalId: "term-1", lines: 5)
        }
        await #expect(throws: LaunchError.unsupported("Sending text to a session")) {
            try await router.send(text: "hi", to: "term-1")
        }
    }

    @Test func pollAsksEachLauncherOnlyAboutItsOwnIds() async throws {
        _ = try await router.poll(candidates: ["foreman-1", "foreman-2"])
        #expect(await tmux.pollCandidates == [["foreman-1", "foreman-2"]])
        #expect(await ghostty.pollCandidates.isEmpty, "no Ghostty session: Ghostty isn't scripted")

        _ = try await ghostty.open([spec(5)], newWindow: false)
        await ghostty.close("term-1", exit: nil)
        _ = try await ghostty.open([spec(6)], newWindow: false)
        let poll = try await router.poll(candidates: ["foreman-1", "term-2"])
        #expect(poll.live == ["term-2"])
        #expect(await ghostty.pollCandidates == [["term-2"]])
    }

    @Test func closeGoesToTheSessionsOwnLauncher() async throws {
        _ = try await ghostty.open([spec(1)], newWindow: false)
        try await router.close(terminalId: "foreman-4")
        try await router.close(terminalId: "term-1")
        #expect(await tmux.closedIds == ["foreman-4"])
        #expect(await ghostty.closedIds == ["term-1"])
    }

    @Test func trustTabsAlwaysOpenInGhostty() async throws {
        try await router.openForUser(spec(0))
        #expect(await ghostty.openCalls.count == 1)
        #expect(await tmux.openCalls.isEmpty)
    }
}
