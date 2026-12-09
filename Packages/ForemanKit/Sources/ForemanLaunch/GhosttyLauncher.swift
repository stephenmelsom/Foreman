import AppKit
import Foundation

/// Drives Ghostty 1.4+ through its AppleScript dictionary (`Ghostty.sdef`): `new surface configuration`,
/// `new window` / `new tab … with configuration`, `name override`, `focus`, terminal ids. The script text comes
/// from `GhosttyScript`.
public final class GhosttyLauncher: TerminalLauncher {
    /// Runs one AppleScript source and returns its result as text, or throws a `LaunchError`.
    public typealias ScriptRunner = @Sendable (String) async throws(LaunchError) -> String

    /// Pause between tabs in one `open` call, so tab creation doesn't race.
    public let spacing: Duration
    private let runScript: ScriptRunner
    private let isInstalled: @Sendable () -> Bool
    private let isRunning: @Sendable () -> Bool

    public init(spacing: Duration = .milliseconds(300)) {
        self.spacing = spacing
        self.runScript = AppleScriptExecutor.shared.run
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

    public func liveTerminalIds() async throws -> Set<String> {
        // Asking a closed Ghostty would launch it.
        guard isInstalled(), isRunning() else { return [] }
        return GhosttyScript.parseIds(try await runScript(GhosttyScript.liveTerminalIds))
    }
}

/// Runs `NSAppleScript` on one dedicated serial queue, off the main actor: NSAppleScript isn't thread-safe, so every
/// script in the process goes through the same queue.
final class AppleScriptExecutor: Sendable {
    static let shared = AppleScriptExecutor()

    private let queue = DispatchQueue(label: "foreman.applescript", qos: .userInitiated)

    func run(_ source: String) async throws(LaunchError) -> String {
        let result: Result<String, LaunchError> = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.execute(source))
            }
        }
        return try result.get()
    }

    private static func execute(_ source: String) -> Result<String, LaunchError> {
        guard let script = NSAppleScript(source: source) else {
            return .failure(.script(message: "Couldn't create the AppleScript.", code: 0))
        }
        var errorInfo: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            let message =
                errorInfo[NSAppleScript.errorMessage] as? String
                ?? errorInfo[NSAppleScript.errorBriefMessage] as? String ?? "Unknown AppleScript error."
            return .failure(LaunchError.from(code: code, message: message))
        }
        return .success(descriptor.stringValue ?? "")
    }
}
