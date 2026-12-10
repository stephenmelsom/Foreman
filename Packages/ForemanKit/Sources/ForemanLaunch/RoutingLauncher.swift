import Foundation

/// Where new sessions run.
public enum LauncherKind: String, CaseIterable, Sendable {
    /// Detached tmux sessions, shown in one Ghostty viewer tab (`TmuxLauncher`).
    case tmux
    /// A Ghostty tab per session, which is the session (`GhosttyLauncher`).
    case ghostty

    public var title: String {
        switch self {
        case .tmux: "tmux (one viewer tab)"
        case .ghostty: "Ghostty tabs"
        }
    }

    /// The stored choice, or (none made yet) tmux if it is installed, else Ghostty tabs.
    public static func resolve(stored: String?, tmuxInstalled: Bool) -> LauncherKind {
        stored.flatMap(LauncherKind.init(rawValue:)) ?? (tmuxInstalled ? .tmux : .ghostty)
    }
}

/// The app's launcher: new sessions go to tmux or Ghostty as `kind` says (read at each launch), while everything
/// about an existing session goes to the launcher its terminal id belongs to (`TmuxLauncher.isSessionId`). So
/// sessions started before the setting changed keep working until they end.
public final class RoutingLauncher: TerminalLauncher {
    public let tmux: any TerminalLauncher
    public let ghostty: any TerminalLauncher
    private let kind: @Sendable () -> LauncherKind

    public init(tmux: any TerminalLauncher, ghostty: any TerminalLauncher, kind: @escaping @Sendable () -> LauncherKind) {
        self.tmux = tmux
        self.ghostty = ghostty
        self.kind = kind
    }

    private func owner(of terminalId: String) -> any TerminalLauncher {
        TmuxLauncher.isSessionId(terminalId) ? tmux : ghostty
    }

    public func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        switch kind() {
        case .tmux: try await tmux.open(specs, newWindow: newWindow)
        case .ghostty: try await ghostty.open(specs, newWindow: newWindow)
        }
    }

    public func focus(terminalId: String) async throws {
        try await owner(of: terminalId).focus(terminalId: terminalId)
    }

    public func liveTerminalIds() async throws -> Set<String> {
        try await tmux.liveTerminalIds().union(ghostty.liveTerminalIds())
    }

    /// Asks each launcher only about its own candidates, and not at all if it has none (so with only tmux sessions,
    /// Ghostty isn't scripted every few seconds).
    public func poll(candidates: Set<String>) async throws -> TerminalPoll {
        let tmuxIds = candidates.filter(TmuxLauncher.isSessionId)
        let ghosttyIds = candidates.subtracting(tmuxIds)
        var result = TerminalPoll(live: [])
        for (launcher, ids) in [(tmux, tmuxIds), (ghostty, ghosttyIds)] where !ids.isEmpty {
            let poll = try await launcher.poll(candidates: ids)
            result.live.formUnion(poll.live)
            result.exits.merge(poll.exits) { first, _ in first }
        }
        return result
    }

    public func send(text: String, to terminalId: String, pressEnter: Bool) async throws {
        try await owner(of: terminalId).send(text: text, to: terminalId, pressEnter: pressEnter)
    }

    public func recentOutput(terminalId: String, lines: Int) async throws -> String {
        try await owner(of: terminalId).recentOutput(terminalId: terminalId, lines: lines)
    }

    public func close(terminalId: String) async throws {
        try await owner(of: terminalId).close(terminalId: terminalId)
    }

    /// Always a Ghostty tab: it's for the user to type into now.
    public func openForUser(_ spec: LaunchSpec) async throws {
        try await ghostty.openForUser(spec)
    }
}
