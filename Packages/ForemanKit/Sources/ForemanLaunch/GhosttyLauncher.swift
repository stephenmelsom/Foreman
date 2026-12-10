import AppKit
import Foundation

/// Drives Ghostty 1.4+ through its AppleScript dictionary (`Ghostty.sdef`): `new surface configuration`,
/// `new window` / `new tab … with configuration`, `name override`, `focus`, terminal ids. The script text comes
/// from `GhosttyScript`; `OSAScriptRunner` runs it, off the main actor, with a timeout.
public final class GhosttyLauncher: TerminalLauncher {
    /// Runs one AppleScript source and returns its result as text, or throws a `LaunchError`.
    public typealias ScriptRunner = @Sendable (String) async throws(LaunchError) -> String

    /// Pause between tabs in one `open` call, so tab creation doesn't race.
    public let spacing: Duration
    private let runScript: ScriptRunner
    private let isInstalled: @Sendable () -> Bool
    private let isRunning: @Sendable () -> Bool

    /// - Parameter scriptTimeout: how long one script may run before it's stopped and fails with -1712.
    public init(spacing: Duration = .milliseconds(300), scriptTimeout: Duration = .seconds(30)) {
        self.spacing = spacing
        let runner = OSAScriptRunner(timeout: scriptTimeout)
        self.runScript = { source throws(LaunchError) in try await runner.run(source) }
        self.isInstalled = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: GhosttyScript.bundleIdentifier) != nil }
        self.isRunning = { !NSRunningApplication.runningApplications(withBundleIdentifier: GhosttyScript.bundleIdentifier).isEmpty }
    }

    /// For tests: a fake script runner and fake installed/running checks.
    init(
        spacing: Duration,
        runScript: @escaping ScriptRunner,
        isInstalled: @escaping @Sendable () -> Bool = { true },
        isRunning: @escaping @Sendable () -> Bool = { true }
    ) {
        self.spacing = spacing
        self.runScript = runScript
        self.isInstalled = isInstalled
        self.isRunning = isRunning
    }

    public func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        guard !specs.isEmpty else { return [] }
        guard isInstalled() else { throw LaunchError.ghosttyNotInstalled }
        var launched: [LaunchedTerminal] = []
        var windowId: String?
        for (index, spec) in specs.enumerated() {
            if index > 0 { try? await Task.sleep(for: spacing) }
            let target: GhosttyScript.Target =
                if let windowId { .window(id: windowId) } else if newWindow { .newWindow } else { .frontWindow }
            do {
                let reply = try await runScript(GhosttyScript.open(spec, target: target))
                let (window, terminal) = try GhosttyScript.parseOpenResult(reply)
                if newWindow { windowId = window }
                launched.append(LaunchedTerminal(featureId: spec.featureId, terminalId: terminal))
            } catch {
                if launched.isEmpty { throw error }
                throw PartialLaunchFailure(launched: launched, error: error)
            }
        }
        return launched
    }

    public func focus(terminalId: String) async throws {
        guard isInstalled() else { throw LaunchError.ghosttyNotInstalled }
        _ = try await runScript(GhosttyScript.focus(terminalId: terminalId))
    }

    public func focus(tty: String) async throws {
        guard isInstalled() else { throw LaunchError.ghosttyNotInstalled }
        _ = try await runScript(GhosttyScript.focus(tty: tty))
    }

    public func liveTerminalIds() async throws -> Set<String> {
        // Asking a closed Ghostty would launch it.
        guard isInstalled(), isRunning() else { return [] }
        return GhosttyScript.parseIds(try await runScript(GhosttyScript.liveTerminalIds))
    }

    public func activate() async throws {
        guard isInstalled() else { throw LaunchError.ghosttyNotInstalled }
        _ = try await runScript(GhosttyScript.activate)
    }
}

/// The terminal app `TmuxLauncher` shows its sessions in: it opens tabs (running `tmux attach`), focuses them, and
/// comes to the front. `GhosttyLauncher` is the real one.
public protocol TerminalViewer: Sendable {
    /// As `TerminalLauncher.open`.
    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal]
    /// Brings the tab to the front; throws if it no longer exists.
    func focus(terminalId: String) async throws
    /// Brings the tab whose terminal runs on `tty` (`/dev/ttys011`) to the front; throws if there is none.
    func focus(tty: String) async throws
    /// Brings the app to the front.
    func activate() async throws
}

extension GhosttyLauncher: TerminalViewer {}

/// Runs AppleScript with `/usr/bin/osascript`, one process per script.
///
/// Not `NSAppleScript`: from a command-line process its first call can hang for minutes, while `osascript` from the
/// same shell returns at once. A process also gives a timeout that really stops the script.
public struct OSAScriptRunner: Sendable {
    /// The AppleScript error number `run` uses when a script runs past its timeout (errAETimeout).
    public static let timeoutCode = -1712

    public var executable: URL
    public var timeout: Duration

    public init(executable: URL = URL(fileURLWithPath: "/usr/bin/osascript"), timeout: Duration = .seconds(30)) {
        self.executable = executable
        self.timeout = timeout
    }

    /// Runs `source` (passed on stdin, so its text reaches osascript byte for byte) and returns its result as text (osascript's trailing newline removed).
    /// Throws `LaunchError.from(code:message:)` with the error number osascript printed, or
    /// `.script(message: "timed out", code: -1712)` after `timeout`.
    public func run(_ source: String) async throws(LaunchError) -> String {
        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                executable: executable, arguments: [], stdin: Data(source.utf8), timeout: timeout)
        } catch is ProcessTimedOut {
            throw .script(message: "timed out", code: Self.timeoutCode)
        } catch is CancellationError {
            throw .script(message: "cancelled", code: -128)
        } catch {
            throw .script(message: "Couldn't run osascript: \(error.localizedDescription)", code: 0)
        }
        guard output.status == 0 else {
            let (message, code) = Self.parseError(output.stderr)
            throw LaunchError.from(code: code, message: message)
        }
        var text = output.stdout
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// Splits osascript's error output, e.g. `12:40: execution error: Ghostty got an error: Not authorized to send
    /// Apple events to Ghostty. (-1743)`, into its message and number. Without a trailing `(<number>)` the code is 0.
    public static func parseError(_ stderr: String) -> (message: String, code: Int) {
        var message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        var code = 0
        if message.hasSuffix(")"), let open = message.range(of: " (", options: .backwards),
            let number = Int(message[open.upperBound..<message.index(before: message.endIndex)])
        {
            code = number
            message = String(message[..<open.lowerBound])
        }
        // Drop the `<start>:<end>: ` source range and the `execution error: ` / `syntax error: ` label.
        if let range = message.range(of: #"^-?\d+:-?\d+: "#, options: .regularExpression) {
            message.removeSubrange(range)
        }
        for label in ["execution error: ", "syntax error: "] where message.hasPrefix(label) {
            message.removeFirst(label.count)
        }
        if message.isEmpty { message = "Unknown AppleScript error." }
        return (message, code)
    }
}
