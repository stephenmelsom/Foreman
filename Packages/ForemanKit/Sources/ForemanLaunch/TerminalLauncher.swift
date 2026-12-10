import Foundation

public struct LaunchedTerminal: Sendable, Hashable {
    public var featureId: Int64
    /// The launcher's stable id for the session: a Ghostty terminal id (a UUID), or a tmux session name
    /// (`foreman-<feature id>`, see `TmuxLauncher`).
    public var terminalId: String
    public init(featureId: Int64, terminalId: String) {
        self.featureId = featureId
        self.terminalId = terminalId
    }
}

/// How a session's process ended, when the launcher can tell (tmux keeps dead panes; Ghostty can't).
public struct TerminalExit: Sendable, Hashable {
    /// The exit status, if the process exited.
    public var status: Int?
    /// The signal that killed it, as tmux names it (e.g. `kill`, `term`), if one did.
    public var signal: String?

    public init(status: Int? = nil, signal: String? = nil) {
        self.status = status
        self.signal = signal
    }

    /// Exited with status 0.
    public var isSuccess: Bool { status == 0 && signal == nil }

    /// `claude exited with status 1`, `claude was killed by signal kill`.
    public var summary: String {
        if let signal { return "claude was killed by signal \(signal)" }
        if let status { return "claude exited with status \(status)" }
        return "claude exited"
    }
}

/// One liveness poll: which terminals are open, and how the ones that ended went (where known).
public struct TerminalPoll: Sendable, Hashable {
    public var live: Set<String>
    /// Ended terminals whose exit the launcher knows, keyed by terminal id. Never contains a live id.
    public var exits: [String: TerminalExit]

    public init(live: Set<String>, exits: [String: TerminalExit] = [:]) {
        self.live = live
        self.exits = exits
    }
}

/// Starts and inspects the terminals sessions run in. `RoutingLauncher` (tmux or Ghostty tabs) is the real one;
/// tests use fakes.
public protocol TerminalLauncher: Sendable {
    /// Starts one session per spec, in order. Ghostty opens a tab per spec: with `newWindow`, the first spec opens a
    /// new window and the rest are tabs in that window; otherwise each opens a tab in the front window (or a new
    /// window if there is none). tmux starts them detached.
    /// Returns one result per spec, in order. Throws `LaunchError` if it failed before any session started,
    /// or `PartialLaunchFailure` if some started before a later one failed.
    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal]
    /// Shows the terminal: brings its Ghostty window and tab to the front (for tmux, points the viewer tab at it).
    func focus(terminalId: String) async throws
    /// Ids of every terminal currently open (empty if there are none, e.g. Ghostty isn't running).
    func liveTerminalIds() async throws -> Set<String>
    /// Which terminals are open, among (at least) `candidates`, the terminal ids the caller cares about, plus the
    /// exits the launcher knows. Default: `liveTerminalIds()`, no exits.
    func poll(candidates: Set<String>) async throws -> TerminalPoll
    /// Types `text` into the terminal's session, then presses Return if `pressEnter`. Default: unsupported.
    func send(text: String, to terminalId: String, pressEnter: Bool) async throws
    /// The last `lines` lines of the terminal's screen and scrollback, trailing blank lines dropped. Default:
    /// unsupported.
    func recentOutput(terminalId: String, lines: Int) async throws -> String
    /// Opens a terminal the user sees straight away (a Ghostty tab), for an interactive one-off such as Claude Code's
    /// trust dialog. Not a session: nothing tracks it. Default: `open([spec], newWindow: false)`.
    func openForUser(_ spec: LaunchSpec) async throws
    /// Ends the terminal's session and closes what shows it. One that is already gone is not an error. Default:
    /// unsupported.
    func close(terminalId: String) async throws
}

extension TerminalLauncher {
    public func poll(candidates: Set<String>) async throws -> TerminalPoll {
        TerminalPoll(live: try await liveTerminalIds())
    }

    public func send(text: String, to terminalId: String, pressEnter: Bool) async throws {
        throw LaunchError.unsupported("Sending text to a session")
    }

    public func recentOutput(terminalId: String, lines: Int) async throws -> String {
        throw LaunchError.unsupported("Reading a session's output")
    }

    public func openForUser(_ spec: LaunchSpec) async throws {
        _ = try await open([spec], newWindow: false)
    }

    public func close(terminalId: String) async throws {
        throw LaunchError.unsupported("Closing a session")
    }

    /// `send(text:to:pressEnter: true)`.
    public func send(text: String, to terminalId: String) async throws {
        try await send(text: text, to: terminalId, pressEnter: true)
    }
}

public enum LaunchError: Error, Sendable, Equatable, LocalizedError {
    /// AppleScript failed: the message and error number osascript reported (-1712 when it timed out).
    case script(message: String, code: Int)
    /// macOS refused Apple Events to Ghostty (System Settings ▸ Privacy & Security ▸ Automation).
    case notAuthorized
    case ghosttyNotInstalled
    /// The launcher is set to tmux, and no tmux executable was found.
    case tmuxNotInstalled
    /// A tmux command failed: what tmux said.
    case tmux(message: String)
    /// This launcher can't do that (e.g. read a Ghostty tab's output). The text names the ability.
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .script(let message, let code): "Ghostty scripting failed (\(code)): \(message)"
        case .notAuthorized: "Foreman isn't allowed to control Ghostty. Allow it in System Settings ▸ Privacy & Security ▸ Automation."
        case .ghosttyNotInstalled: "Ghostty isn't installed."
        case .tmuxNotInstalled:
            "tmux isn't installed, and Foreman is set to run sessions in tmux. Install it (brew install tmux), or choose Ghostty tabs in Foreman ▸ Settings."
        case .tmux(let message): "tmux failed: \(message)"
        case .unsupported(let ability): "\(ability) needs a session that runs in tmux."
        }
    }

    /// Maps an AppleScript / Apple Event error number to a `LaunchError`.
    public static func from(code: Int, message: String) -> LaunchError {
        switch code {
        case -1743: .notAuthorized  // errAEEventNotPermitted
        case -10814: .ghosttyNotInstalled  // kLSApplicationNotFoundErr
        default: .script(message: message, code: code)
        }
    }
}

/// `open` started some of its sessions, then failed: `launched` are the ones that exist (in spec order, a prefix of
/// the specs), `error` is why the next one didn't start.
public struct PartialLaunchFailure: Error, Sendable, Equatable, LocalizedError {
    public var launched: [LaunchedTerminal]
    public var error: LaunchError

    public init(launched: [LaunchedTerminal], error: LaunchError) {
        self.launched = launched
        self.error = error
    }

    public var errorDescription: String? { error.errorDescription }
}
