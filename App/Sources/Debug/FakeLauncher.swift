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
        }

        init() {}

        var openedSpecs: [LaunchSpec] { state.withLock { $0.opened } }
        var focusedIds: [String] { state.withLock { $0.focused } }

        func close(terminalId: String) {
            _ = state.withLock { $0.live.remove(terminalId) }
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

    /// Reports every PR as open.
    struct FakePRStatusChecker: PRStatusChecker {
        var state: PRState = .open
        func state(of prUrl: String) async throws -> PRState { state }
    }
#endif
