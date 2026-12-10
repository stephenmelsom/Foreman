import Darwin
import Foundation
import Synchronization

/// Runs every session detached in tmux, on Foreman's own server (`tmux -L foreman`, with `TmuxConfig` as its config),
/// and shows them in a single Ghostty viewer tab.
///
/// - **Hosting**: Execute runs `tmux new-session -d -s foreman-<feature id> -c <dir> <login shell> -l -i -c 'source
///   <launch script>'`. The script (`writeLaunchScript`) deletes itself, `cd`s to the directory and `exec`s the
///   spec's command line, so the pane's process *is* claude: the user's PATH comes from their login and interactive
///   rc files, as it does when Ghostty types the line into a shell, and the pane's exit status is claude's. The
///   terminal id is the session name.
/// - **Liveness**: `remain-on-exit` keeps a pane after claude exits; `poll` reports dead panes as ended, with their
///   exit status. A dead session is killed when the feature starts again.
/// - **Viewing**: `focus` points the viewer at the session: it raises the tab already showing it, else switches an
///   attached client to it (`switch-client`), else opens one Ghostty tab running `tmux attach`. So all of Foreman
///   needs one tab, however many sessions run. With `tabPerSession`, Execute instead opens a tab per session, like
///   the Ghostty launcher.
public final class TmuxLauncher: TerminalLauncher {
    /// Every session's name starts with this; Ghostty terminal ids (UUIDs) never do.
    public static let sessionPrefix = "foreman-"
    /// The user option holding the session's title (`#12 Add dark mode`), shown as the viewer tab's title.
    public static let titleOption = "@foreman_title"

    public static func sessionName(featureId: Int64) -> String { "\(sessionPrefix)\(featureId)" }

    /// The socket for a database: `foreman` for the default one, `foreman-<hash>` for any other (`FOREMAN_DB`), so
    /// two databases' feature #3 never share a session.
    public static func socketName(databasePath: String, defaultPath: String) -> String {
        if databasePath == defaultPath { return "foreman" }
        var hash: UInt32 = 2_166_136_261  // FNV-1a: stable across launches, unlike `hashValue`.
        for byte in databasePath.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return "foreman-" + String(format: "%08x", hash)
    }

    /// Whether `terminalId` names a tmux session (rather than a Ghostty terminal).
    public static func isSessionId(_ terminalId: String) -> Bool { terminalId.hasPrefix(sessionPrefix) }

    /// Nil when tmux isn't installed: `open` then throws `LaunchError.tmuxNotInstalled`, and nothing is live.
    public let server: TmuxServer?
    /// The shell sessions start in, normally the user's login shell.
    public let shell: String
    /// Its options before `-c`: `-l -i`, so it reads the login and interactive rc files a Ghostty tab's shell would.
    public let shellOptions: [String]
    /// Holds `tmux.conf` and the `launch/` scripts.
    public let supportDirectory: URL
    private let viewer: any TerminalViewer
    private let tabPerSession: @Sendable () -> Bool
    private let state = Mutex(State())

    private struct State {
        var prepared = false
        /// The Ghostty tab of the single viewer, as far as this process knows.
        var viewerTab: String?
        /// With `tabPerSession`: each session's own tab.
        var sessionTabs: [String: String] = [:]
    }

    /// - Parameters:
    ///   - executable: tmux (`TmuxLocator.find()`), or nil if it isn't installed.
    ///   - socketName: the `-L` socket; tests use a throwaway one.
    ///   - viewer: opens and raises the Ghostty tabs that attach to sessions.
    ///   - tabPerSession: read at each `open`: whether Execute also opens a tab per session.
    ///   - environment: tmux's environment, if not this process's (tests use it to run tmux as a GUI app would).
    public init(
        executable: URL?, socketName: String = "foreman", supportDirectory: URL, viewer: any TerminalViewer,
        shell: String = TmuxLauncher.loginShell(), shellOptions: [String] = ["-l", "-i"],
        tabPerSession: @escaping @Sendable () -> Bool = { false }, environment: [String: String]? = nil
    ) {
        self.shellOptions = shellOptions
        self.supportDirectory = supportDirectory
        self.server = executable.map {
            TmuxServer(
                executable: $0, socketName: socketName,
                configPath: supportDirectory.appendingPathComponent("tmux.conf").path, environment: environment)
        }
        self.viewer = viewer
        self.shell = shell
        self.tabPerSession = tabPerSession
    }

    /// The user's login shell from the user database (GUI apps don't reliably get `$SHELL`), else `/bin/zsh`.
    public static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    // MARK: - Sessions

    public func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        guard !specs.isEmpty else { return [] }
        guard let server else { throw LaunchError.tmuxNotInstalled }
        try await prepare(server)
        var launched: [LaunchedTerminal] = []
        for spec in specs {
            do {
                launched.append(LaunchedTerminal(featureId: spec.featureId, terminalId: try await start(spec, on: server)))
            } catch let error as LaunchError {
                if launched.isEmpty { throw error }
                throw PartialLaunchFailure(launched: launched, error: error)
            }
        }
        if tabPerSession() {
            // The sessions run whatever happens to their tabs: a tab that fails to open is opened again by Focus.
            let tabs = (try? await viewer.open(launched.map { attachSpec(session: $0.terminalId, server: server) }, newWindow: newWindow)) ?? []
            state.withLock { state in
                for (session, tab) in zip(launched, tabs) { state.sessionTabs[session.terminalId] = tab.terminalId }
            }
        }
        return launched
    }

    /// Writes the config and launch directory once per process. A server that is already running (started by an
    /// earlier Foreman) re-reads the config, so a newer Foreman's settings apply to it too.
    private func prepare(_ server: TmuxServer) async throws {
        guard !state.withLock({ $0.prepared }) else { return }
        do {
            try FileManager.default.createDirectory(at: launchDirectory, withIntermediateDirectories: true)
            try Data(TmuxConfig.text.utf8).write(to: URL(fileURLWithPath: server.configPath), options: .atomic)
        } catch {
            throw LaunchError.tmux(message: "Couldn't write \(server.configPath): \(error.localizedDescription)")
        }
        _ = try? await server.run(["source-file", server.configPath])
        state.withLock { $0.prepared = true }
    }

    private var launchDirectory: URL { supportDirectory.appendingPathComponent("launch", isDirectory: true) }

    /// Starts `spec`'s session, detached, and returns its name. A dead session of the same name (the feature's last
    /// run) is killed first; a live one is an error.
    private func start(_ spec: LaunchSpec, on server: TmuxServer) async throws -> String {
        let name = Self.sessionName(featureId: spec.featureId)
        if let pane = try await panes(server)[name] {
            if pane.isLive { throw LaunchError.tmux(message: "session \(name) is already running.") }
            _ = try await server.check(["kill-session", "-t", "=\(name)"])
        }
        let script = try writeLaunchScript(spec, session: name)
        do {
            _ = try await server.check(
                ["new-session", "-d", "-s", name, "-n", "claude", "-c", spec.workingDirectory]
                    + [shell] + shellOptions + ["-c", "source \(ClaudeCommand.shellQuote(script.path))"])
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw error
        }
        // Cosmetic: the viewer tab's title. The session runs without it.
        _ = try? await server.check(["set-option", "-t", "=\(name):", Self.titleOption, spec.tabTitle])
        return name
    }

    /// `launch/<session>-<uuid>.sh`, which the session's shell sources: it removes itself, `cd`s to the directory
    /// (rc files may have moved), and `exec`s the command line, so claude replaces the shell.
    func writeLaunchScript(_ spec: LaunchSpec, session: String) throws -> URL {
        let url = launchDirectory.appendingPathComponent("\(session)-\(UUID().uuidString).sh")
        let text = Self.launchScript(path: url.path, spec: spec, session: session)
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            throw LaunchError.tmux(message: "Couldn't write \(url.path): \(error.localizedDescription)")
        }
        return url
    }

    /// The launch script's text (works in zsh, bash and fish).
    static func launchScript(path: String, spec: LaunchSpec, session: String) -> String {
        [
            "# Foreman starts tmux session \(session) with this script, which then deletes itself.",
            "rm -f -- \(ClaudeCommand.shellQuote(path))",
            "cd -- \(ClaudeCommand.shellQuote(spec.workingDirectory)) || exit 1",
            "exec \(spec.commandLine)",
            "",
        ].joined(separator: "\n")
    }

    // MARK: - Liveness

    /// One `foreman-*` session's panes, as `list-panes` reports them.
    struct PaneState: Equatable {
        var isLive: Bool
        /// The first dead pane's exit, when no pane is live.
        var exit: TerminalExit?
    }

    /// Every `foreman-*` session, live or dead. Empty when the server isn't running.
    func panes(_ server: TmuxServer) async throws -> [String: PaneState] {
        let output = try await server.run(
            ["list-panes", "-a", "-F", "#{session_name}\t#{pane_dead}\t#{pane_dead_status}\t#{pane_dead_signal}"])
        guard output.status == 0 else {
            if TmuxServer.isNotRunning(output.stderr) { return [:] }
            throw LaunchError.tmux(message: TmuxServer.message(output))
        }
        return Self.parsePanes(output.stdout)
    }

    static func parsePanes(_ text: String) -> [String: PaneState] {
        var out: [String: PaneState] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, isSessionId(fields[0]) else { continue }
            let live = fields[1] != "1"
            var state = out[fields[0]] ?? PaneState(isLive: false, exit: nil)
            if live {
                state = PaneState(isLive: true, exit: nil)
            } else if !state.isLive, state.exit == nil {
                state.exit = TerminalExit(status: Int(fields[2]), signal: fields[3].isEmpty ? nil : fields[3])
            }
            out[fields[0]] = state
        }
        return out
    }

    public func poll(candidates: Set<String>) async throws -> TerminalPoll {
        guard let server else { return TerminalPoll(live: []) }
        var poll = TerminalPoll(live: [])
        for (name, pane) in try await panes(server) {
            if pane.isLive { poll.live.insert(name) } else if let exit = pane.exit { poll.exits[name] = exit }
        }
        return poll
    }

    public func liveTerminalIds() async throws -> Set<String> {
        try await poll(candidates: []).live
    }

    // MARK: - Viewing

    /// A tmux client: a terminal attached to one of the server's sessions.
    struct Client: Equatable {
        var name: String
        var session: String
        var activity: Int
        /// The terminal it runs in (`/dev/ttys011`), which is how its Ghostty tab is found.
        var tty: String = ""
    }

    enum FocusAction: Equatable {
        /// A client already shows the session: bring its tab forward.
        case raise(Client)
        /// Point this client at the session.
        case switchClient(Client)
        /// Open a tab attached to the session.
        case openTab
    }

    /// What Focus does, given the attached clients: raise a client already on `session`; else (one viewer for all)
    /// switch the most recently used client; else open a tab. With `tabPerSession`, a session nobody shows gets its
    /// own tab rather than taking over another session's.
    static func focusAction(session: String, clients: [Client], tabPerSession: Bool) -> FocusAction {
        if let client = clients.first(where: { $0.session == session }) { return .raise(client) }
        if !tabPerSession, let client = clients.max(by: { $0.activity < $1.activity }) {
            return .switchClient(client)
        }
        return .openTab
    }

    public func focus(terminalId: String) async throws {
        guard let server else { throw LaunchError.tmuxNotInstalled }
        guard try await panes(server)[terminalId] != nil else {
            throw LaunchError.tmux(message: "session \(terminalId) no longer exists.")
        }
        let perSession = tabPerSession()
        switch Self.focusAction(session: terminalId, clients: try await clients(server), tabPerSession: perSession) {
        case .raise(let client):
            try await raise(client: client, tab: state.withLock { $0.sessionTabs[terminalId] ?? $0.viewerTab })
        case .switchClient(let client):
            _ = try await server.check(["switch-client", "-c", client.name, "-t", "=\(terminalId)"])
            try await raise(client: client, tab: state.withLock { $0.viewerTab })
        case .openTab:
            let tab = try await viewer.open([attachSpec(session: terminalId, server: server)], newWindow: false).first
            state.withLock { state in
                if perSession { state.sessionTabs[terminalId] = tab?.terminalId } else { state.viewerTab = tab?.terminalId }
            }
        }
    }

    /// Brings the client's tab forward: the Ghostty terminal on its tty, which works whichever Foreman opened the
    /// tab (one opened by an earlier Foreman, before a restart, has no tab id this process knows). Else the tab
    /// recorded for it, else just Ghostty.
    private func raise(client: Client, tab: String?) async throws {
        if !client.tty.isEmpty, (try? await viewer.focus(tty: client.tty)) != nil { return }
        if let tab, (try? await viewer.focus(terminalId: tab)) != nil { return }
        try await viewer.activate()
    }

    private func clients(_ server: TmuxServer) async throws -> [Client] {
        let output = try await server.check([
            "list-clients", "-F", "#{client_name}\t#{client_session}\t#{client_activity}\t#{client_tty}",
        ])
        return Self.parseClients(output)
    }

    static func parseClients(_ text: String) -> [Client] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4 else { return nil }
            return Client(name: fields[0], session: fields[1], activity: Int(fields[2]) ?? 0, tty: fields[3])
        }
    }

    /// A Ghostty tab running `exec tmux -L <socket> attach-session -t '=<session>'` (the tab closes when it
    /// detaches). Untitled, so tmux's `set-titles` names it after the session it shows.
    func attachSpec(session: String, server: TmuxServer) -> LaunchSpec {
        let words = [
            "exec", ClaudeCommand.shellQuote(server.executable.path), "-L", ClaudeCommand.shellQuote(server.socketName),
            "attach-session", "-t", ClaudeCommand.shellQuote("=\(session)"),
        ]
        return LaunchSpec(
            featureId: 0, tabTitle: "", workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            commandLine: ClaudeCommand.sanitize(words.joined(separator: " ")), environment: [:])
    }

    public func openForUser(_ spec: LaunchSpec) async throws {
        _ = try await viewer.open([spec], newWindow: false)
    }

    /// Kills the session, live or dead. With `tabPerSession` its clients are detached first, so the session's own tab
    /// exits rather than moving to another session; the single viewer instead moves on (`detach-on-destroy off`),
    /// and closes once no session is left. A session (or server) that is already gone is not an error.
    public func close(terminalId: String) async throws {
        guard let server, try await panes(server)[terminalId] != nil else { return }
        if tabPerSession() {
            _ = try? await server.check(["detach-client", "-s", "=\(terminalId)"])
            _ = state.withLock { $0.sessionTabs.removeValue(forKey: terminalId) }
        }
        _ = try await server.check(["kill-session", "-t", "=\(terminalId)"])
    }

    // MARK: - Input and output

    /// Pastes `text` into the session's pane (through a tmux buffer, so any text arrives byte for byte; bracketed if
    /// it spans lines, so claude takes it as one paste), then presses Return.
    public func send(text: String, to terminalId: String, pressEnter: Bool) async throws {
        guard let server else { throw LaunchError.tmuxNotInstalled }
        let target = "=\(terminalId):"
        if !text.isEmpty {
            let buffer = "foreman-send-\(UUID().uuidString)"
            _ = try await server.check(["load-buffer", "-b", buffer, "-"], stdin: Data(text.utf8))
            let bracketed = text.contains(where: \.isNewline) ? ["-p"] : []
            _ = try await server.check(["paste-buffer", "-d", "-b", buffer] + bracketed + ["-t", target])
        }
        if pressEnter {
            _ = try await server.check(["send-keys", "-t", target, "Enter"])
        }
    }

    public func recentOutput(terminalId: String, lines: Int) async throws -> String {
        guard let server else { throw LaunchError.tmuxNotInstalled }
        let count = max(1, lines)
        let text = try await server.check(["capture-pane", "-p", "-t", "=\(terminalId):", "-S", "-\(count)"])
        return Self.lastLines(text, count)
    }

    /// The last `count` lines of `text`, trailing blank lines (an empty screen's bottom) dropped.
    static func lastLines(_ text: String, _ count: Int) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.replacing(/\s+$/, with: "")
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        return lines.suffix(count).joined(separator: "\n")
    }
}

/// tmux on one socket (`-L`), with Foreman's config (`-f`, read when the server starts).
public struct TmuxServer: Sendable {
    public var executable: URL
    public var socketName: String
    public var configPath: String
    /// tmux's environment; nil for this process's.
    public var environment: [String: String]? = nil
    public var timeout: Duration = .seconds(10)

    /// Runs `tmux -u -L <socket> -f <config> <arguments>` and returns whatever happened.
    ///
    /// `-u` because an app opened from the Finder or Dock has no `LANG`/`LC_*`, and in a non-UTF-8 locale tmux
    /// prints every non-printable character of a format as `_`: the tabs between `list-panes -F` fields with them,
    /// so no session would parse and every one would look ended (and Execute would hit "duplicate session").
    func run(_ arguments: [String], stdin: Data? = nil) async throws(LaunchError) -> ProcessOutput {
        do {
            return try await ProcessRunner.run(
                executable: executable, arguments: ["-u", "-L", socketName, "-f", configPath] + arguments, stdin: stdin,
                environment: environment, timeout: timeout)
        } catch let error as ProcessTimedOut {
            throw .tmux(message: error.localizedDescription)
        } catch {
            throw .tmux(message: "Couldn't run \(executable.path): \(error.localizedDescription)")
        }
    }

    /// Like `run`, but a non-zero exit throws `LaunchError.tmux` with what tmux printed. Returns stdout.
    @discardableResult
    func check(_ arguments: [String], stdin: Data? = nil) async throws(LaunchError) -> String {
        let output = try await run(arguments, stdin: stdin)
        guard output.status == 0 else { throw .tmux(message: Self.message(output)) }
        return output.stdout
    }

    static func message(_ output: ProcessOutput) -> String {
        let text = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "exit status \(output.status)" : text
    }

    /// tmux's complaint when no server runs on the socket (or its directory doesn't exist yet).
    static func isNotRunning(_ stderr: String) -> Bool {
        stderr.contains("no server running") || stderr.contains("error connecting to")
    }
}

/// Finds the tmux executable. A GUI app's PATH is `/usr/bin:/bin:/usr/sbin:/sbin`, so the usual package manager
/// directories are searched too.
public enum TmuxLocator {
    public static let searchDirectories = [
        "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/run/current-system/sw/bin", "~/.nix-profile/bin",
    ]

    public static func find(
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let directories = (path ?? "").split(separator: ":").map(String.init) + searchDirectories
        for directory in directories where !directory.isEmpty {
            let candidate = ((directory as NSString).expandingTildeInPath as NSString).appendingPathComponent("tmux")
            if isExecutable(candidate) { return URL(fileURLWithPath: candidate) }
        }
        return nil
    }
}

/// The config of Foreman's tmux server. Only that server reads it (`-L foreman -f …`): the user's own tmux and
/// `~/.tmux.conf` are untouched, and theirs doesn't apply here.
public enum TmuxConfig {
    public static let text = """
        # Foreman's tmux server (tmux -L foreman). Foreman rewrites this file each time it launches, and
        # ~/.tmux.conf is not read. Attach with: tmux -L foreman attach

        # Keep a session's pane after claude exits, so Foreman can read the exit status (and you the last screen).
        set -g remain-on-exit on

        # Claude Code under tmux (https://code.claude.com/docs/en/terminal-config): Shift+Enter inserts a newline,
        # and notifications and focus reports reach Ghostty.
        set -s extended-keys on
        set -as terminal-features 'xterm*:extkeys'
        set -g allow-passthrough on
        set -g focus-events on

        # True colour, from the outer terminal through to claude, which otherwise clamps to 256 colours under tmux.
        set -g default-terminal 'tmux-256color'
        set -as terminal-features 'xterm*:RGB'
        set-environment -g COLORTERM truecolor
        set-environment -g CLAUDE_CODE_TMUX_TRUECOLOR 1

        # Sessions start detached: a roomy size until a viewer attaches, plenty of scrollback, wheel scrolling.
        set -g default-size 200x50
        set -g history-limit 50000
        set -g mouse on
        set -s escape-time 10

        # One viewer for every session: when the session it shows goes away, it moves to another one.
        set -g detach-on-destroy off
        set -g automatic-rename off
        set -g set-titles on
        set -g set-titles-string '#{?@foreman_title,#{@foreman_title},#S}'
        set -g status-left-length 30
        set -g status-left '[#S] '
        set -g status-right 'Foreman · detach: prefix d '

        """
}
