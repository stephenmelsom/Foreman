import Foundation
@testable import ForemanLaunch
import ForemanStore

/// A store on a fresh temp file, removed when the test's value goes away.
final class TempStore {
    let dir: URL
    let store: FeatureStore

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-tests-\(UUID().uuidString)")
        store = try FeatureStore(path: dir.appendingPathComponent("foreman.db").path)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }
}

/// Records every call; hands out terminal ids `term-1`, `term-2`, …; can fail or "close" terminals.
actor FakeLauncher: TerminalLauncher {
    struct OpenCall: Sendable {
        var specs: [LaunchSpec]
        var newWindow: Bool
    }

    private(set) var openCalls: [OpenCall] = []
    private(set) var focused: [String] = []
    private(set) var live: Set<String> = []
    private var counter = 0
    /// Thrown by the next `open` calls while set.
    var failure: LaunchError?
    /// Open this many tabs, then fail with `failure` (as `PartialLaunchFailure`).
    var failAfter: Int?

    func setFailure(_ error: LaunchError?, after: Int? = nil) {
        failure = error
        failAfter = after
    }

    /// The user closed the tab.
    func close(_ terminalId: String) { live.remove(terminalId) }

    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        openCalls.append(OpenCall(specs: specs, newWindow: newWindow))
        if let failure, failAfter == nil { throw failure }
        var out: [LaunchedTerminal] = []
        for spec in specs {
            if let failure, let failAfter, out.count == failAfter {
                throw PartialLaunchFailure(launched: out, error: failure)
            }
            counter += 1
            let id = "term-\(counter)"
            live.insert(id)
            out.append(LaunchedTerminal(featureId: spec.featureId, terminalId: id))
        }
        return out
    }

    func focus(terminalId: String) async throws {
        guard live.contains(terminalId) else { throw LaunchError.script(message: "no such terminal", code: -1728) }
        focused.append(terminalId)
    }

    func liveTerminalIds() async throws -> Set<String> { live }
}

actor FakePRChecker: PRStatusChecker {
    var states: [String: PRState] = [:]
    private(set) var asked: [String] = []

    func set(_ url: String, _ state: PRState) { states[url] = state }

    func state(of prUrl: String) async throws -> PRState {
        asked.append(prUrl)
        guard let state = states[prUrl] else {
            throw PRCheckError.ghFailed(url: prUrl, status: 1, message: "no pull requests found")
        }
        return state
    }
}

/// Runs `script` with `/bin/zsh -f -c` (no rc files) and returns stdout: proves the shell parses our quoting.
func zsh(_ script: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-f", "-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

extension Feature {
    static func make(_ id: Int64, project: Int64 = 1, _ title: String = "Feature", status: FeatureStatus = .ready) -> Feature {
        Feature(id: id, projectId: project, title: title, status: status)
    }
}
