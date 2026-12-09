import ForemanLaunch
import ForemanStore
import Foundation

/// How the app wires its dependencies. Release builds always use the real launcher, checker and refresh.
///
/// Debug builds read these launch arguments (`open … --args -ForemanFakes YES`) or environment variables:
/// - `-ForemanFakes YES` / `FOREMAN_FAKES=1`: use `FakeLauncher`, `FakePRStatusChecker` and `FakePRMerger` instead of
///   tmux/Ghostty and `gh`.
/// - `-ForemanBackgroundRefresh YES|NO` / `FOREMAN_BACKGROUND_REFRESH=1|0`: run `coordinator.runBackgroundRefresh()`.
/// - `-ForemanSimulateLiveness YES|NO` / `FOREMAN_SIMULATE_LIVENESS=1|0`: treat in-progress features that have a run
///   as live instead of asking `coordinator.isLive`, so the UI can show live rows without the coordinator.
/// - `-ForemanNotifications YES|NO` / `FOREMAN_NOTIFICATIONS=1|0`: post macOS notifications for key events.
/// - `-ForemanSeedDemo YES` / `FOREMAN_SEED_DEMO=1`: fill an empty database with demo projects and features.
/// - `-ForemanSelect 3` or `-ForemanSelect 3,5`: select these feature ids at launch (for screenshots).
/// - `-ForemanShowSheet new|settings|sendBack|bulk|merge`: open that sheet at launch (settings: the first project;
///   sendBack and merge: the selected feature; bulk: a preview plan built from the selection without the
///   coordinator).
struct AppConfiguration: Sendable {
    var useFakes = false
    var backgroundRefresh = true
    var watchChanges = true
    /// Post macOS notifications (`UserNotificationsNotifier`). Off in tests, which pass their own notifier.
    var postNotifications = true
    var simulateLiveness = false
    var seedDemo = false
    var initialSelection: Set<Int64> = []
    var initialSheet: String?
    /// Execute reads the global default model from `UserDefaults.standard` (`AppSettings`).
    var readsUserDefaults = true

    static let live = AppConfiguration()

    /// For tests: no background work at all, liveness supplied by the test, and none of the user's settings.
    static let testing = AppConfiguration(
        useFakes: true, backgroundRefresh: false, watchChanges: false, postNotifications: false,
        simulateLiveness: false, seedDemo: false, readsUserDefaults: false)

    static func fromProcess(
        arguments: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppConfiguration {
        var config = AppConfiguration.live
        #if DEBUG
            func flag(_ argument: String, _ variable: String) -> Bool? {
                if arguments.object(forKey: argument) != nil { return arguments.bool(forKey: argument) }
                if let value = environment[variable]?.lowercased(), !value.isEmpty {
                    return ["1", "yes", "true"].contains(value)
                }
                return nil
            }
            config.useFakes = flag("ForemanFakes", "FOREMAN_FAKES") ?? false
            config.backgroundRefresh = flag("ForemanBackgroundRefresh", "FOREMAN_BACKGROUND_REFRESH") ?? true
            config.postNotifications = flag("ForemanNotifications", "FOREMAN_NOTIFICATIONS") ?? true
            config.simulateLiveness = flag("ForemanSimulateLiveness", "FOREMAN_SIMULATE_LIVENESS") ?? false
            config.seedDemo = flag("ForemanSeedDemo", "FOREMAN_SEED_DEMO") ?? false
            config.initialSheet = arguments.string(forKey: "ForemanShowSheet")
            let select = arguments.string(forKey: "ForemanSelect") ?? ""
            config.initialSelection = Set(select.split(separator: ",").compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) })
        #endif
        return config
    }

    #if DEBUG
        /// With `-ForemanFakes`: one in-memory GitHub, so PR checks see what the fake merges did.
        static let fakeGitHub = FakePRMerger()
    #endif

    func makeLauncher(databasePath: String = DatabaseLocation.path()) -> any TerminalLauncher {
        #if DEBUG
            if useFakes { return FakeLauncher() }
        #endif
        return LauncherSettings.makeLauncher(databasePath: databasePath)
    }

    func makePRChecker() -> any PRStatusChecker {
        #if DEBUG
            if useFakes { return Self.fakeGitHub }
        #endif
        return GitHubCLIStatusChecker()
    }

    func makeMerger() -> any PRMerger {
        #if DEBUG
            if useFakes { return Self.fakeGitHub }
        #endif
        return GitHubCLIMerger()
    }
}
