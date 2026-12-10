#if DEBUG
    import ForemanLaunch
    import ForemanStore
    import Foundation
    import Synchronization

    /// Stands in for Ghostty: every spec "opens" a terminal with a fresh UUID, which stays live until `close`.
    /// Used with `-ForemanFakes YES` and by the app tests.
    final class FakeLauncher: TerminalLauncher {
        private let state = Mutex<State>(State())

        private struct State {
            var opened: [LaunchSpec] = []
            var live: Set<String> = []
            var focused: [String] = []
            var sent: [String] = []
        }

        init() {}

        var openedSpecs: [LaunchSpec] { state.withLock { $0.opened } }
        var focusedIds: [String] { state.withLock { $0.focused } }

        var sentTexts: [String] { state.withLock { $0.sent } }

        func send(text: String, to terminalId: String, pressEnter: Bool) async throws {
            state.withLock { $0.sent.append(text) }
        }

        /// The user closed the terminal's tab.
        func closeTab(_ terminalId: String) {
            _ = state.withLock { $0.live.remove(terminalId) }
        }

        func close(terminalId: String) async throws {
            closeTab(terminalId)
        }

        func open(_ specs: [LaunchSpec], newWindow: Bool) async throws -> [LaunchedTerminal] {
            state.withLock { state in
                specs.map { spec in
                    let id = UUID().uuidString
                    state.opened.append(spec)
                    state.live.insert(id)
                    return LaunchedTerminal(featureId: spec.featureId, terminalId: id)
                }
            }
        }

        func focus(terminalId: String) async throws {
            state.withLock { $0.focused.append(terminalId) }
        }

        func liveTerminalIds() async throws -> Set<String> {
            state.withLock { $0.live }
        }
    }

    /// Reports every PR as open, with passing checks and no review decision.
    struct FakePRStatusChecker: PRStatusChecker {
        var status = PRStatus(state: .open, checks: .passing)
        func status(of prUrl: String) async throws -> PRStatus { status }
    }

    /// A GitHub in memory, for `-ForemanFakes` and the app tests: every PR starts open, clean and approved with passing
    /// checks; merging records the request and marks it merged (or, with `--auto`, enables auto-merge). Checks PR
    /// state too, so a merge reaches `done` as it would with `gh`.
    final class FakePRMerger: PRMerger, PRStatusChecker {
        private let state = Mutex<State>(State())

        private struct State {
            var statuses: [String: PRMergeStatus] = [:]
            var requests: [MergeRequest] = []
            var failure: MergeFailure?
        }

        init() {}

        static let head = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"

        var requests: [MergeRequest] { state.withLock { $0.requests } }

        /// The next merges fail with `failure` (nil: they succeed).
        func setFailure(_ failure: MergeFailure?) { state.withLock { $0.failure = failure } }

        func set(_ status: PRMergeStatus) { state.withLock { $0.statuses[status.url] = status } }

        private static func initial(_ url: String) -> PRMergeStatus {
            let number = Int(url.split(separator: "/").last ?? "") ?? 1
            return PRMergeStatus(
                url: url, number: number, title: "Pull request #\(number)", state: .open, headRefOid: head,
                reviewDecision: .approved, checks: PRChecks(passed: 3))
        }

        func mergeStatus(of prUrl: String) async throws -> PRMergeStatus {
            state.withLock { $0.statuses[prUrl] ?? Self.initial(prUrl) }
        }

        func status(of prUrl: String) async throws -> PRStatus {
            let pr = state.withLock { $0.statuses[prUrl] ?? Self.initial(prUrl) }
            return PRStatus(
                state: pr.state, checks: pr.checks.rollup, reviewDecision: pr.reviewDecision,
                failingChecks: pr.checks.failing)
        }

        func repoMergeSettings(_ repo: RepoReference) async throws -> RepoMergeSettings {
            RepoMergeSettings(allowedMethods: MergeMethod.allCases)
        }

        func merge(_ request: MergeRequest) async throws {
            try state.withLock { state in
                state.requests.append(request)
                if let failure = state.failure { throw failure }
                var status = state.statuses[request.url] ?? Self.initial(request.url)
                if request.auto {
                    status.autoMerge = PRAutoMerge(method: request.method, enabledAt: Date())
                } else if status.isMergeQueueEnabled {
                    status.isInMergeQueue = true
                } else {
                    status.state = .merged
                }
                state.statuses[request.url] = status
            }
        }

        func disableAutoMerge(prUrl: String) async throws {
            state.withLock { $0.statuses[prUrl]?.autoMerge = nil }
        }
    }
#endif
