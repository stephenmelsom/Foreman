import Foundation

public struct LaunchedTerminal: Sendable, Hashable {
    public var featureId: Int64
    /// Ghostty's stable terminal id.
    public var terminalId: String
    public init(featureId: Int64, terminalId: String) {
        self.featureId = featureId
        self.terminalId = terminalId
    }
}

/// Opens and inspects terminals. `GhosttyLauncher` is the real one; tests use fakes.
public protocol TerminalLauncher: Sendable {
    /// Opens one tab per spec, in order. With `newWindow`, the first spec opens a new window and the rest are tabs
    /// in that window; otherwise each opens a tab in the front window (or a new window if there is none).
    /// Returns one result per spec, in order. Throws `LaunchError` if the scripting call fails before any tab opened,
    /// or `PartialLaunchFailure` if some tabs opened before a later one failed.
    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal]
    /// Brings the terminal's window and tab to the front.
    func focus(terminalId: String) async throws
    /// Ids of every terminal currently open in Ghostty (empty if Ghostty isn't running).
    func liveTerminalIds() async throws -> Set<String>
}

public enum LaunchError: Error, Sendable, Equatable, LocalizedError {
    /// AppleScript failed: the message and error number osascript reported (-1712 when it timed out).
    case script(message: String, code: Int)
    /// macOS refused Apple Events to Ghostty (System Settings ▸ Privacy & Security ▸ Automation).
    case notAuthorized
    case ghosttyNotInstalled

    public var errorDescription: String? {
        switch self {
        case .script(let message, let code): "Ghostty scripting failed (\(code)): \(message)"
        case .notAuthorized: "Foreman isn't allowed to control Ghostty. Allow it in System Settings ▸ Privacy & Security ▸ Automation."
        case .ghosttyNotInstalled: "Ghostty isn't installed."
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

/// `open` opened some of its tabs, then failed: `launched` are the tabs that exist (in spec order, a prefix of the
/// specs), `error` is why the next one didn't open.
public struct PartialLaunchFailure: Error, Sendable, Equatable, LocalizedError {
    public var launched: [LaunchedTerminal]
    public var error: LaunchError

    public init(launched: [LaunchedTerminal], error: LaunchError) {
        self.launched = launched
        self.error = error
    }

    public var errorDescription: String? { error.errorDescription }
}
