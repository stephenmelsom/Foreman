import Foundation
import Testing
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

/// Records every call; hands out terminal ids `term-1`, `term-2`, … (Ghostty-like: Foreman can't type into them) or,
/// with `useTmuxIds()`, `foreman-1`, … (tmux-like); can fail or "close" terminals.
actor FakeLauncher: TerminalLauncher {
    private var idPrefix = "term-"
    /// Hands out tmux-like ids from now on, which Foreman can type into.
    func useTmuxIds() { idPrefix = TmuxLauncher.sessionPrefix }
    /// Every `send`: the text and the terminal it went to.
    private(set) var sent: [(text: String, terminalId: String)] = []
    /// Thrown by `send` while set.
    private var sendFailure: LaunchError?
    func setSendFailure(_ error: LaunchError?) { sendFailure = error }

    /// Like the real launchers: Ghostty-like ids can't be typed into, tmux-like ones record the text.
    func send(text: String, to terminalId: String, pressEnter: Bool) async throws {
        if let sendFailure { throw sendFailure }
        guard TmuxLauncher.isSessionId(terminalId) else { throw LaunchError.unsupported("Sending text to a session") }
        guard live.contains(terminalId) else { throw LaunchError.tmux(message: "can't find session") }
        sent.append((text, terminalId))
    }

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
    private var holdingOpens = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdingLiveIds = false
    private var liveIdWaiters: [CheckedContinuation<Void, Never>] = []

    /// `open` calls record themselves, then wait for `releaseOpens()` (a slow Ghostty).
    func holdOpens() { holdingOpens = true }
    func releaseOpens() {
        holdingOpens = false
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }

    /// `liveTerminalIds` takes its answer straight away, then waits for `releaseLiveIds()` before returning it.
    func holdLiveIds() { holdingLiveIds = true }
    func releaseLiveIds() {
        holdingLiveIds = false
        liveIdWaiters.forEach { $0.resume() }
        liveIdWaiters = []
    }
    private(set) var liveIdCalls = 0

    func setFailure(_ error: LaunchError?, after: Int? = nil) {
        failure = error
        failAfter = after
    }

    /// How closed terminals exited, reported by `poll` (as tmux would).
    private(set) var exits: [String: TerminalExit] = [:]
    /// The candidates of every `poll`.
    private(set) var pollCandidates: [Set<String>] = []

    /// The user closed the tab (or, with `exit`, its claude exited and the launcher saw how).
    func close(_ terminalId: String, exit: TerminalExit? = nil) {
        live.remove(terminalId)
        if let exit { exits[terminalId] = exit }
    }

    /// Every `close(terminalId:)`: the sessions Foreman ended.
    private(set) var closedIds: [String] = []
    /// Thrown by `close(terminalId:)` while set.
    private var closeFailure: LaunchError?
    func setCloseFailure(_ error: LaunchError?) { closeFailure = error }

    /// Foreman ended the session: it is gone, dead pane and all.
    func close(terminalId: String) async throws {
        if let closeFailure { throw closeFailure }
        closedIds.append(terminalId)
        live.remove(terminalId)
        exits[terminalId] = nil
    }

    func poll(candidates: Set<String>) async throws -> TerminalPoll {
        pollCandidates.append(candidates)
        return TerminalPoll(live: try await liveTerminalIds(), exits: exits)
    }

    func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
        openCalls.append(OpenCall(specs: specs, newWindow: newWindow))
        if holdingOpens { await withCheckedContinuation { openWaiters.append($0) } }
        if let failure, failAfter == nil { throw failure }
        var out: [LaunchedTerminal] = []
        for spec in specs {
            if let failure, let failAfter, out.count == failAfter {
                throw PartialLaunchFailure(launched: out, error: failure)
            }
            counter += 1
            let id = "\(idPrefix)\(counter)"
            live.insert(id)
            out.append(LaunchedTerminal(featureId: spec.featureId, terminalId: id))
        }
        return out
    }

    func focus(terminalId: String) async throws {
        guard live.contains(terminalId) else { throw LaunchError.script(message: "no such terminal", code: -1728) }
        focused.append(terminalId)
    }

    func liveTerminalIds() async throws -> Set<String> {
        let answer = live
        liveIdCalls += 1
        if holdingLiveIds { await withCheckedContinuation { liveIdWaiters.append($0) } }
        return answer
    }
}

/// A temp Claude Code `projects` directory, for `TranscriptUsageReader.activity`.
struct FakeTranscripts {
    let root: URL
    var reader: TranscriptUsageReader { TranscriptUsageReader(projectsDirectory: root) }

    init(in dir: URL) { root = dir.appendingPathComponent("projects") }

    /// Writes session `sessionId`'s transcript so it reads as idle at its prompt, or mid-turn.
    func write(sessionId: String, idle: Bool) throws {
        func record(_ type: String, stop: String? = nil) -> String {
            let reason = stop.map { #","stop_reason":"\#($0)""# } ?? ""
            return #"{"type":"\#(type)","message":{"content":[{"type":"text","text":"x"}]\#(reason)}}"# + "\n"
        }
        let url = root.appendingPathComponent("-repo/\(sessionId).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((record("user") + record("assistant", stop: idle ? "end_turn" : "tool_use")).utf8).write(to: url)
    }
}

actor FakePRChecker: PRStatusChecker {
    var statuses: [String: PRStatus] = [:]
    private(set) var asked: [String] = []
    /// Runs while `gh` "is working", before the answer comes back.
    var whileAsking: (@Sendable (String) async throws -> Void)?

    func set(_ url: String, _ state: PRState) { statuses[url] = PRStatus(state: state) }
    func set(_ url: String, _ status: PRStatus) { statuses[url] = status }
    func setWhileAsking(_ body: (@Sendable (String) async throws -> Void)?) { whileAsking = body }

    func status(of prUrl: String) async throws -> PRStatus {
        asked.append(prUrl)
        try await whileAsking?(prUrl)
        guard let status = statuses[prUrl] else {
            throw PRCheckError.ghFailed(url: prUrl, status: 1, message: "no pull requests found")
        }
        return status
    }
}

/// A `gh` that merges in memory: records every request, answers `mergeStatus` from `statuses`, and runs `onMerge`
/// (e.g. to make the PR checker report it merged) or throws `failure`.
actor FakePRMerger: PRMerger {
    var statuses: [String: PRMergeStatus] = [:]
    var repo = RepoMergeSettings(allowedMethods: [.squash, .merge, .rebase])
    var failure: MergeFailure?
    var onMerge: (@Sendable (MergeRequest) async -> PRMergeStatus?)?
    private(set) var requests: [MergeRequest] = []
    private(set) var disabled: [String] = []
    private(set) var repoQueries: [RepoReference] = []

    func set(_ status: PRMergeStatus) { statuses[status.url] = status }
    func setRepo(_ settings: RepoMergeSettings) { repo = settings }
    func setFailure(_ failure: MergeFailure?) { self.failure = failure }
    /// After a successful merge, the PR's status becomes what `body` returns (unchanged if nil).
    func setOnMerge(_ body: (@Sendable (MergeRequest) async -> PRMergeStatus?)?) { onMerge = body }

    func mergeStatus(of prUrl: String) async throws -> PRMergeStatus {
        guard let status = statuses[prUrl] else {
            throw PRCheckError.ghFailed(url: prUrl, status: 1, message: "no pull requests found")
        }
        return status
    }

    func repoMergeSettings(_ repo: RepoReference) async throws -> RepoMergeSettings {
        repoQueries.append(repo)
        return self.repo
    }

    func merge(_ request: MergeRequest) async throws {
        requests.append(request)
        if let failure { throw failure }
        if let next = await onMerge?(request) { statuses[request.url] = next }
    }

    func disableAutoMerge(prUrl: String) async throws {
        disabled.append(prUrl)
        if let failure { throw failure }
        statuses[prUrl]?.autoMerge = nil
    }
}

/// The words zsh splits `line` into (no rc files, nothing run): proves what the typed command line means.
func shellWords(_ line: String) throws -> [String] {
    try zsh("for a in " + line + "; do printf '%s\\0' \"$a\"; done")
        .split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
}

/// Polls `condition` (every 5 ms, up to 5 s).
@MainActor
func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<1000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition never became true")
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
