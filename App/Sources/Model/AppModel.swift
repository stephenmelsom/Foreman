import AppKit
import ForemanLaunch
import ForemanStore
import Foundation
import Observation

/// Who wrote something: the human at the keyboard, or the app's own automation.
enum Author {
    static let user = "user"
    static let foreman = "foreman"
}

/// A status change the project's `DoneContract` refused, waiting for the user to confirm an override.
struct ContractOverride: Identifiable, Equatable {
    let id = UUID()
    var featureId: Int64
    var featureTitle: String
    var change: FeatureChange
    var violation: DoneContractViolation

    var message: String {
        switch violation {
        case .missingPullRequest:
            "This project's definition of done is an open PR, and none is recorded. Mark it anyway?"
        case .missingBranch:
            "This project's definition of done is a commit on a branch, and no branch is recorded. Mark it anyway?"
        case .missingSteps(let steps, _):
            "These workflow steps aren't logged: \(steps.joined(separator: ", ")). Mark it anyway?"
        case .pullRequestNotMerged:
            "This project's features are done when their PR merges, and Foreman hasn't seen it merge. Mark it done anyway?"
        }
    }
}

/// A single Execute of a feature whose blockers aren't all done, waiting for the user to confirm.
struct BlockedExecute: Identifiable, Equatable {
    let id = UUID()
    var featureId: Int64
    var message: String
}

/// The sheets the main window presents. One at a time.
enum ActiveSheet: Identifiable, Equatable {
    case newFeature(projectId: Int64?)
    case projectSettings(Int64)
    case bulkExecute(BatchPlan)
    /// Send Back, its note prefilled (e.g. from a failed merge).
    case sendBack(Int64, note: String = "")
    case cleanUpWorktrees(WorktreeCleanupPlan)
    /// The merge confirmation of a review feature's PR.
    case merge(Int64)

    var id: String {
        switch self {
        case .newFeature: "new"
        case .projectSettings(let id): "settings-\(id)"
        case .bulkExecute: "bulk"
        case .sendBack(let id, _): "send-back-\(id)"
        case .merge(let id): "merge-\(id)"
        case .cleanUpWorktrees(let plan): "clean-up-\(plan.projectId)"
        }
    }
}

/// The app's state: the store's projects and features, the selection, and every write and Execute action.
///
/// All writes go through `FeatureStore`; after each one (and whenever `ChangeWatcher` sees a commit from another
/// process) `reload()` re-reads everything.
@MainActor
@Observable
final class AppModel {
    let store: FeatureStore
    let coordinator: ExecutionCoordinator
    let configuration: AppConfiguration
    @ObservationIgnored private let watcher: ChangeWatcher?
    /// Nil when notifications are off (`AppConfiguration.postNotifications`) and no notifier was passed.
    @ObservationIgnored let notifications: NotificationController?
    /// Brings the main window forward (set by the window, which has the `openWindow` action).
    @ObservationIgnored var openMainWindow: (() -> Void)?

    // MARK: Data (from the store)

    private(set) var projects: [Project] = []
    private(set) var features: [Feature] = []
    private(set) var latestRuns: [Int64: Run] = [:]
    private(set) var lastNoteDates: [Int64: Date] = [:]
    /// The questions still waiting for the user (`FeatureStore.openQuestions`).
    private(set) var openQuestions: [Int64: Note] = [:]
    /// Which features block which (`FeatureStore.dependencyGraph`).
    private(set) var dependencies: DependencyGraph = .empty
    /// Every run summed per project, for projects that have any.
    private(set) var projectTotals: [Int64: RunTotals] = [:]
    /// Notes and runs of the single selected feature.
    private(set) var selectedDetail: FeatureDetail?
    /// Advances every 30 s so "recent activity" dots expire.
    private(set) var now = Date()

    // MARK: UI state

    var sidebarSelection: SidebarItem? = .allFeatures {
        didSet {
            guard sidebarSelection != oldValue else { return }
            let visible = Set(visibleFeatures.map(\.key))
            let kept = featureSelection.intersection(visible)
            if kept != featureSelection { featureSelection = kept }
        }
    }

    var featureSelection: Set<Int64> = [] {
        didSet { if featureSelection != oldValue { loadDetail() } }
    }

    var searchText = ""
    var activeSheet: ActiveSheet?
    var pendingOverride: ContractOverride?
    var pendingBlockedExecute: BlockedExecute?
    /// An error to show in an alert.
    var errorMessage: String?
    /// When set, these features count as live instead of asking the coordinator (tests and `-ForemanSimulateLiveness`).
    var simulatedLiveIds: Set<Int64>?
    /// The coordinator error the user last dismissed. The background refresh reports a persistent failure again every
    /// few seconds; the banner doesn't bring back the message the user just closed.
    private(set) var dismissedCoordinatorError: String?

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    // MARK: - Init

    /// `notifier` replaces the real `UserNotificationsNotifier` (tests); `notificationDefaults` holds the Settings
    /// toggles and the last-seen feature states.
    init(
        store: FeatureStore, launcher: any TerminalLauncher, prChecker: any PRStatusChecker,
        merger: (any PRMerger)? = nil, configuration: AppConfiguration, notifier: (any FeatureNotifier)? = nil,
        notificationDefaults: UserDefaults = .standard
    ) {
        self.store = store
        self.configuration = configuration
        coordinator = ExecutionCoordinator(
            store: store, launcher: launcher, prChecker: prChecker, merger: merger ?? configuration.makeMerger())
        // Fakes never run claude, so Claude Code's workspace trust doesn't apply.
        if configuration.useFakes { coordinator.trustCheck = { _ in true } }
        if configuration.readsUserDefaults {
            coordinator.globalSettings = { AppSettings.globalSettings() }
            coordinator.discoverAgents = { AgentCatalog.discover(repoPath: $0) }
            coordinator.refreshIntervals = { RefreshSettings.intervals() }
        }
        watcher = configuration.watchChanges ? try? ChangeWatcher(store: store) : nil
        if let notifier = notifier ?? (configuration.postNotifications ? UserNotificationsNotifier() : nil) {
            notifications = NotificationController(
                notifier: notifier, defaults: notificationDefaults, databasePath: store.path)
        } else {
            notifications = nil
        }
        // Demo and test data has no transcripts; never read the real ones for it.
        if !configuration.useFakes, configuration.readsUserDefaults { coordinator.usageReader = .standard() }
        if configuration.simulateLiveness { simulatedLiveIds = [] }
        reload()
        notifications?.notifier.onOpen = { [weak self] id in self?.reveal(featureId: id) }
        coordinator.onEvent = { [weak self] event in self?.notify(event) }
        featureSelection = configuration.initialSelection.intersection(features.map(\.key))
        #if DEBUG
            if let sheet = configuration.initialSheet { activeSheet = DebugSheets.sheet(named: sheet, model: self) }
        #endif
    }

    convenience init(
        storePath: String, launcher: any TerminalLauncher, prChecker: any PRStatusChecker,
        merger: (any PRMerger)? = nil, configuration: AppConfiguration, notifier: (any FeatureNotifier)? = nil,
        notificationDefaults: UserDefaults = .standard
    ) throws {
        try self.init(
            store: FeatureStore(path: storePath), launcher: launcher, prChecker: prChecker, merger: merger,
            configuration: configuration, notifier: notifier, notificationDefaults: notificationDefaults)
    }

    /// The app's model: the default database, and the launcher/checker `configuration` picks.
    static func launch(configuration: AppConfiguration = .fromProcess()) throws -> AppModel {
        let store = try FeatureStore.openDefault()
        #if DEBUG
            if configuration.seedDemo { try DemoSeeder.seedIfEmpty(store) }
        #endif
        return AppModel(
            store: store, launcher: configuration.makeLauncher(databasePath: store.path),
            prChecker: configuration.makePRChecker(),
            configuration: configuration)
    }

    /// Starts watching the database, the activity clock and (if configured) the coordinator's background refresh.
    /// Safe to call more than once.
    func start() {
        guard tasks.isEmpty else { return }
        notifications?.notifier.requestAuthorization()
        if let watcher {
            let changes = watcher.changes()
            tasks.append(Task { [weak self] in
                for await _ in changes {
                    guard let self else { return }
                    self.reload()
                }
            })
        }
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                self?.now = Date()
            }
        })
        if configuration.backgroundRefresh {
            let coordinator = coordinator
            tasks.append(Task { await coordinator.runBackgroundRefresh() })
        }
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
    }

    /// Whether Check Pull Requests Now can do anything: only while the background refresh runs.
    var canCheckPullRequestsNow: Bool { configuration.backgroundRefresh }

    /// Polls every watched PR at the background refresh's next tick, instead of after the rest of its interval.
    func checkPullRequestsNow() {
        coordinator.refreshNow(.prs)
    }

    // MARK: - Reading

    /// Re-reads projects, features, latest runs, note dates and the selected feature's detail.
    func reload() {
        do {
            let projects = try store.projects()
            let features = try store.features()
            let runs = try store.latestRuns()
            let notes = try store.lastNoteDates()
            let projectOfFeature = Dictionary(uniqueKeysWithValues: features.map { ($0.key, $0.projectId) })
            let totals = Dictionary(grouping: try store.allRuns()) { projectOfFeature[$0.featureId] ?? -1 }
                .mapValues { RunTotals(runs: $0) }
            if totals != projectTotals { projectTotals = totals }
            if projects != self.projects { self.projects = projects }
            if features != self.features { self.features = features }
            if runs != latestRuns { latestRuns = runs }
            if notes != lastNoteDates { lastNoteDates = notes }
            let questions = try store.openQuestions()
            if questions != openQuestions { openQuestions = questions }
            let graph = try store.dependencyGraph()
            if graph != dependencies { dependencies = graph }
            notifications?.featuresChanged(
                features, projectNames: projectNames,
                statusAuthor: { [store] id in try? store.notes(featureId: id).last { $0.kind == .status }?.author })
            try notifications?.questionsChanged(store: store, features: features, projectNames: projectNames)
            now = Date()
            if simulatedLiveIds != nil, configuration.simulateLiveness {
                let live = Set(features.filter { $0.status == .inProgress && runs[$0.key] != nil }.map(\.key))
                if live != simulatedLiveIds { simulatedLiveIds = live }
            }
            pruneSelection()
            loadDetail()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pruneSelection() {
        let existing = Set(features.map(\.key))
        let kept = featureSelection.intersection(existing)
        if kept != featureSelection { featureSelection = kept }
        if case .project(let id) = sidebarSelection, !projects.contains(where: { $0.id == id }) {
            sidebarSelection = .allFeatures
        }
    }

    private func loadDetail() {
        guard featureSelection.count == 1, let id = featureSelection.first else {
            if selectedDetail != nil { selectedDetail = nil }
            return
        }
        let detail = try? store.detail(featureId: id)
        if detail != selectedDetail { selectedDetail = detail }
    }

    // MARK: - Notifications

    private func notify(_ event: CoordinatorEvent) {
        notifications?.handle(event, feature: try? store.feature(id: event.featureId), projectNames: projectNames)
    }

    /// Shows the feature: selects it (widening the sidebar scope and clearing the search if they hide it) and brings
    /// the window forward. What clicking a notification does.
    func reveal(featureId: Int64) {
        reload()
        guard let feature = feature(id: featureId) else { return }
        if let scope = sidebarSelection, !FeatureQuery.inScope(feature, scope: scope, isLive: isLive, needsAnswer: needsAnswer) {
            sidebarSelection = .allFeatures
        }
        if !FeatureQuery.matches(feature, terms: FeatureQuery.searchTerms(searchText), projectName: projectNames[feature.projectId]) {
            searchText = ""
        }
        featureSelection = [featureId]
        showMainWindow()
    }

    /// Brings Foreman forward, reopening the main window if it was closed.
    func showMainWindow() {
        NSApp?.activate()
        openMainWindow?()
    }

    var projectsById: [Int64: Project] {
        Dictionary(uniqueKeysWithValues: projects.compactMap { p in p.id.map { ($0, p) } })
    }

    var projectNames: [Int64: String] { projectsById.mapValues(\.name) }

    func project(id: Int64) -> Project? { projects.first { $0.id == id } }

    func feature(id: Int64) -> Feature? { features.first { $0.id == id } }

    func isLive(_ featureId: Int64) -> Bool {
        if let simulatedLiveIds { return simulatedLiveIds.contains(featureId) }
        return coordinator.isLive(featureId: featureId)
    }

    func isQueued(_ featureId: Int64) -> Bool { coordinator.queue.contains(featureId) }

    /// The session ended while the feature is in progress: it has a run, but nothing is open, starting or queued
    /// (`ExecutionCoordinator.isStalled`). Resume or Send Back to Ready clears it.
    func isStalled(_ feature: Feature) -> Bool {
        if simulatedLiveIds != nil {
            let id = feature.key
            return feature.status == .inProgress && latestRuns[id] != nil && !hasSession(id) && !isQueued(id)
        }
        return coordinator.isStalled(feature)
    }

    /// A session for the feature is open or being opened, so starting another would run two at once.
    private func hasSession(_ featureId: Int64) -> Bool {
        isLive(featureId) || coordinator.isStarting(featureId: featureId)
    }

    /// Why Execute can't start the feature now, or nil if it can. One rule for every Execute entry point.
    func executeRefusal(_ featureId: Int64) -> String? {
        guard let feature = feature(id: featureId) else { return "Feature #\(featureId) no longer exists." }
        if feature.status.isClosed { return "#\(featureId) is \(feature.status.title.lowercased())." }
        if hasSession(featureId) { return "#\(featureId) is already running." }
        if isQueued(featureId) { return "#\(featureId) is already queued." }
        return nil
    }

    /// A single-feature Execute may start it: it isn't done or dropped, running, starting or queued.
    func canExecute(_ featureId: Int64) -> Bool { executeRefusal(featureId) == nil }

    /// Resume may reopen the feature's latest session: it has one, and no session or queued start is pending.
    func canResume(_ featureId: Int64) -> Bool {
        feature(id: featureId) != nil && latestRuns[featureId] != nil && !hasSession(featureId) && !isQueued(featureId)
    }

    /// Whether Execute applies to `ids`: several always open the bulk sheet (its plan reports skips), one must pass
    /// `canExecute`.
    func canExecute(selection ids: Set<Int64>) -> Bool {
        switch ids.count {
        case 0: false
        case 1: canExecute(ids.first!)
        default: true
        }
    }

    /// The coordinator's background error, unless it's the one the user dismissed.
    var bannerError: String? {
        guard let error = coordinator.lastError, error != dismissedCoordinatorError else { return nil }
        return error
    }

    /// Closes the banner: clears the coordinator's error and keeps the same message from coming straight back.
    func dismissBannerError() {
        if let error = coordinator.lastError { dismissedCoordinatorError = error }
        coordinator.lastError = nil
    }

    func hasRecentActivity(_ featureId: Int64) -> Bool {
        FeatureQuery.hasRecentActivity(lastNote: lastNoteDates[featureId], now: now)
    }

    /// The features the current sidebar selection and search show, in display order.
    var visibleFeatures: [Feature] {
        FeatureQuery.filter(
            features, scope: sidebarSelection ?? .allFeatures, search: searchText, projectNames: projectNames,
            isLive: isLive, needsAnswer: needsAnswer)
    }

    var sections: [FeatureSection] { FeatureQuery.sections(visibleFeatures) }

    func needsAnswer(_ featureId: Int64) -> Bool { openQuestions[featureId] != nil }

    var needsYouCount: Int { openQuestions.count }

    var reviewCount: Int { features.count { $0.status == .review } }

    var runningCount: Int { features.count { isLive($0.key) } }

    /// Open (not done or dropped) features per project.
    func openCount(projectId: Int64) -> Int {
        features.count { $0.projectId == projectId && !$0.status.isClosed }
    }

    /// Selected features in list order.
    var selectedFeatures: [Feature] { features.filter { featureSelection.contains($0.key) } }

    /// The project New Feature starts with: the selected project, else the selected feature's, else the first.
    var defaultProjectIdForNewFeature: Int64? {
        if case .project(let id) = sidebarSelection { return id }
        if let feature = selectedFeatures.first { return feature.projectId }
        return projects.first?.id
    }

    // MARK: - Projects

    /// Adds the git repository containing `url` as a project. The project is the repo's main checkout, named after it,
    /// even when `url` is a linked worktree or a subfolder. Throws `AddProjectError.notARepository` outside git, and
    /// `StoreError.duplicateProject` if the repo is already tracked.
    @discardableResult
    func addProject(at url: URL, git: GitRunner = GitRepo.system) throws -> Project {
        guard let main = GitRepo.mainCheckout(of: url.path, git: git) else {
            throw AddProjectError.notARepository(folder: (url.path as NSString).abbreviatingWithTildeInPath)
        }
        let mainURL = URL(fileURLWithPath: main, isDirectory: true)
        let project = try store.addProject(Project(name: mainURL.lastPathComponent, repoPath: mainURL.path))
        reload()
        if let id = project.id { sidebarSelection = .project(id) }
        return project
    }

    func addProjectWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Project"
        panel.message = "Choose a git repository's main checkout."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt { try addProject(at: url) }
    }

    func updateProject(_ project: Project) {
        attempt { try store.updateProject(project) }
        reload()
    }

    func removeProject(id: Int64) {
        attempt { try store.deleteProject(id: id) }
        reload()
    }

    // MARK: - Features

    @discardableResult
    func createFeature(
        projectId: Int64, title: String, body: String, acceptance: String, priority: Int, status: FeatureStatus,
        settings: SessionSettings = .none
    ) -> Feature? {
        let created = attempt {
            try store.createFeature(
                projectId: projectId, title: title, body: body, acceptance: acceptance, status: status,
                priority: priority, model: settings.model, effort: settings.effort, createdBy: Author.user)
        }
        reload()
        guard let created, let id = created.id else { return nil }
        if let scope = sidebarSelection, !FeatureQuery.inScope(created, scope: scope, isLive: isLive, needsAnswer: needsAnswer) {
            sidebarSelection = .project(projectId)
        }
        searchText = ""
        featureSelection = [id]
        return created
    }

    /// A user edit that doesn't change the status (title, spec, priority…).
    func updateFeature(id: Int64, _ change: FeatureChange) {
        attempt { try store.updateFeature(id: id, change, author: Author.user) }
        reload()
    }

    /// A user status change. If the project's definition of done refuses it, asks for confirmation instead
    /// (`pendingOverride`); `confirmOverride` then retries without the contract.
    func setStatus(featureId: Int64, to status: FeatureStatus, statusNote: String? = nil) {
        apply(FeatureChange(status: status, statusNote: statusNote), to: featureId)
    }

    private func apply(_ change: FeatureChange, to featureId: Int64) {
        do {
            try store.updateFeature(id: featureId, change, author: Author.user)
        } catch let violation as DoneContractViolation {
            pendingOverride = ContractOverride(
                featureId: featureId, featureTitle: feature(id: featureId)?.title ?? "", change: change,
                violation: violation)
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }

    func confirmOverride(_ override: ContractOverride) {
        attempt { try store.updateFeature(id: override.featureId, override.change, author: Author.user, enforceContract: false) }
        if pendingOverride == override { pendingOverride = nil }
        reload()
    }

    /// Review → in progress, with a "changes requested" note, then tells the feature's session
    /// (`ExecutionCoordinator.deliverSendBack`): typed into a live tmux session, or its ended session resumed on it.
    /// A live Ghostty tab can't be told, which an alert says.
    func sendBack(featureId: Int64, note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? "changes requested" : "changes requested: \(trimmed)"
        setStatus(featureId: featureId, to: .inProgress, statusNote: text)
        guard simulatedLiveIds == nil, feature(id: featureId)?.status == .inProgress else { return }
        run { [weak self] coordinator in
            if try await coordinator.deliverSendBack(featureId: featureId, note: trimmed) == .ghosttyTab {
                self?.errorMessage = "Sent back. Its session runs in a Ghostty tab, which Foreman can't type into: "
                    + "tell it there what to change."
            }
        }
    }

    /// A stalled feature goes back to Ready, so it can be executed afresh later.
    func sendBackToReady(featureId: Int64) {
        setStatus(featureId: featureId, to: .ready, statusNote: "session ended")
    }

    func drop(featureId: Int64) {
        setStatus(featureId: featureId, to: .dropped)
    }

    // MARK: - Dependencies

    /// The blockers of an open feature that aren't done (open or dropped), sorted. None for a closed feature.
    func pendingBlockers(_ featureId: Int64) -> [Int64] {
        guard let feature = feature(id: featureId), !feature.status.isClosed else { return [] }
        return dependencies.blockers(of: featureId).filter { dependencies.statuses[$0] != .done }
    }

    /// Features the user may add as blockers of `featureId`: not done or dropped, not itself or a blocker already,
    /// and not waiting (directly or not) on it, which would make a loop. In list order.
    func blockerCandidates(for featureId: Int64) -> [Feature] {
        let existing = Set(dependencies.blockers(of: featureId))
        return features.filter { candidate in
            let id = candidate.key
            return !candidate.status.isClosed && id != featureId && !existing.contains(id)
                && !dependencies.wouldCreateCycle(featureId: featureId, blockedBy: id)
        }
    }

    func addBlocker(featureId: Int64, blockedBy blocker: Int64) {
        attempt { try store.addDependency(featureId: featureId, blockedBy: blocker, author: Author.user) }
        reload()
    }

    func removeBlocker(featureId: Int64, blockedBy blocker: Int64) {
        attempt { try store.removeDependency(featureId: featureId, blockedBy: blocker, author: Author.user) }
        reload()
    }

    func addNote(featureId: Int64, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        attempt { try store.addNote(featureId: featureId, author: Author.user, body: trimmed) }
        reload()
    }

    // MARK: - Questions

    /// Saves the user's answer and types it into the feature's session; says so if it couldn't be delivered.
    @discardableResult
    func answer(questionId: Int64, featureId: Int64, text: String) -> Task<Void, Never>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let coordinator = coordinator
        return Task { [weak self] in
            do {
                switch try await coordinator.answer(questionId: questionId, featureId: featureId, text: trimmed) {
                case .sent: break
                case .noSession:
                    self?.errorMessage =
                        "Your answer is saved on #\(featureId), but no session is running to receive it. Resume or Execute the feature and the session can read it there."
                case .failed(let reason):
                    self?.errorMessage =
                        "Your answer is saved on #\(featureId), but it couldn't be typed into the session: \(reason)"
                }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.reload()
        }
    }

    /// For a question dealt with elsewhere (e.g. typed in the terminal): records a reply without sending anything.
    func markAnswered(questionId: Int64) {
        attempt { try store.answerQuestion(noteId: questionId, author: Author.user, body: "Marked as answered.") }
        reload()
    }

    // MARK: - Execute

    /// One feature starts straight away (if `canExecute`); several open the bulk confirmation sheet with the
    /// coordinator's plan, which reports the ones it skips.
    func requestExecute(featureIds: [Int64]) {
        guard !featureIds.isEmpty else { return }
        if featureIds.count == 1 {
            let id = featureIds[0]
            if let refusal = executeRefusal(id) {
                errorMessage = refusal
                return
            }
            let blockers = pendingBlockers(id)
            if !blockers.isEmpty {
                let list = blockers.map { blocker in
                    "#\(blocker) (\(dependencies.statuses[blocker]?.title ?? "missing"))"
                }
                pendingBlockedExecute = BlockedExecute(
                    featureId: id,
                    message: "#\(id) is blocked by \(ListFormatter.localizedString(byJoining: list)), not done yet. "
                        + "Its session won't have that work. Execute it anyway?")
                return
            }
            run { try await $0.execute(featureId: id) }
            return
        }
        guard let plan = attempt({ try coordinator.plan(featureIds: featureIds) }) else { return }
        activeSheet = .bulkExecute(plan)
    }

    /// Starts a blocked feature the user confirmed (`pendingBlockedExecute`).
    func confirmBlockedExecute(_ pending: BlockedExecute) {
        if pendingBlockedExecute == pending { pendingBlockedExecute = nil }
        if let refusal = executeRefusal(pending.featureId) {
            errorMessage = refusal
            return
        }
        run { try await $0.execute(featureId: pending.featureId) }
    }

    func executeSelection() {
        requestExecute(featureIds: selectedFeatures.map(\.key))
    }

    /// Every Ready feature of the project, in list order.
    func executeAllReady(projectId: Int64) {
        let ids = features.filter { $0.projectId == projectId && $0.status == .ready }.map(\.key)
        guard !ids.isEmpty else {
            errorMessage = "\(project(id: projectId)?.name ?? "This project") has no Ready features."
            return
        }
        requestExecute(featureIds: ids)
    }

    /// Starts a bulk Execute. `settings` override those of every feature that doesn't set them itself.
    func start(_ plan: BatchPlan, settings: SessionSettings = .none) {
        run { try await $0.execute(plan, settings: settings) }
    }

    /// A feature's settings at every level, for showing what applies and where it comes from.
    func settingLayers(feature: Feature?, projectId: Int64?, batch: SessionSettings = .none)
        -> (model: SettingLayers<String>, effort: SettingLayers<ClaudeEffort>, subagents: SettingLayers<SubagentPolicy>)
    {
        let own = feature?.sessionSettings ?? .none
        let defaults = projectId.flatMap { self.project(id: $0) }?.sessionSettings ?? .none
        let global = configuration.readsUserDefaults ? AppSettings.globalSettings() : .none
        return (
            SettingLayers(feature: own.model, batch: batch.model, project: defaults.model, global: global.model),
            SettingLayers(feature: own.effort, batch: batch.effort, project: defaults.effort, global: global.effort),
            SettingLayers(
                feature: own.subagents, batch: batch.subagents, project: defaults.subagents,
                global: global.subagents)
        )
    }

    /// The subagent types to offer for `project`'s sessions (`AgentCatalog.knownTypes`): Claude's built-in ones, the
    /// project's custom agents, and (outside tests) the user's and the repo's agent files. Without a project, the
    /// built-in ones and the user's.
    func knownAgentTypes(project: Project?) -> [String] {
        AgentCatalog.knownTypes(project: project, discovered: discoveredAgents(repoPath: project?.repoPath))
    }

    /// The user's and the repo's agent files (`AgentCatalog.discover`); none in tests.
    func discoveredAgents(repoPath: String?) -> [String] {
        configuration.readsUserDefaults ? AgentCatalog.discover(repoPath: repoPath) : []
    }

    func resume(featureId: Int64) {
        guard canResume(featureId) else { return }
        run { try await $0.resume(featureId: featureId) }
    }

    /// `onFailure` runs after the error is set: the menu bar uses it to show the window the alert appears in.
    func focus(featureId: Int64, onFailure: (@MainActor () -> Void)? = nil) {
        run(onFailure: onFailure) { try await $0.focus(featureId: featureId) }
    }

    /// Whether the feature's latest session runs in tmux, so its screen can be previewed (and Focus works on it
    /// after claude exits, while tmux keeps the pane).
    func hasSessionPreview(_ featureId: Int64) -> Bool {
        simulatedLiveIds == nil && coordinator.supportsSessionIO(featureId: featureId)
    }

    /// The last lines of the feature's tmux session, or nil if there is none (any more).
    func recentOutput(featureId: Int64, lines: Int) async -> String? {
        try? await coordinator.recentOutput(featureId: featureId, lines: lines)
    }

    /// Opens plain `claude` in the project's repo so the user can accept Claude Code's trust dialog.
    func openTrustTab(projectId: Int64) {
        run { try await $0.openTrustTab(projectId: projectId) }
    }

    func removeFromQueue(featureId: Int64) {
        coordinator.removeFromQueue(featureId: featureId)
    }

    // MARK: - Worktree cleanup

    /// The feature's worktree folder (`<repo>/.claude/worktrees/<name>` of its latest run with one), if it exists.
    func worktreePath(_ detail: FeatureDetail) -> String? {
        guard let name = WorktreeCleaner.worktreeName(runs: detail.runs) else { return nil }
        let path = WorktreeCleaner.path(repo: detail.project.repoPath, name: name)
        return ClaudeCommand.directoryExists(path) ? path : nil
    }

    /// Whether the worktree of the feature's latest run still exists (the list's quick check; the detail uses
    /// `worktreePath`).
    func hasWorktree(_ featureId: Int64) -> Bool {
        guard let name = latestRuns[featureId]?.worktreeName, !name.isEmpty, let feature = feature(id: featureId),
            let project = project(id: feature.projectId)
        else { return false }
        return ClaudeCommand.directoryExists(WorktreeCleaner.path(repo: project.repoPath, name: name))
    }

    /// Why Clean Up Worktree can't run for the feature now, or nil if it can. Uncommitted changes are only found when
    /// it runs (it reports them then).
    func worktreeCleanupRefusal(_ featureId: Int64) -> String? {
        guard let feature = feature(id: featureId) else { return "Feature #\(featureId) no longer exists." }
        if !feature.status.isClosed { return "Only done or dropped features' worktrees are cleaned up." }
        if hasSession(featureId) || isQueued(featureId) { return "Its session is still open. Close the terminal first." }
        return nil
    }

    /// Removes the feature's worktree (`git worktree remove`, never forced). If Foreman keeps it, says why.
    func cleanUpWorktree(featureId: Int64) {
        if let refusal = worktreeCleanupRefusal(featureId) {
            errorMessage = refusal
            return
        }
        let coordinator = coordinator
        Task { [weak self] in
            do {
                let report = try await coordinator.cleanUpWorktree(featureId: featureId)
                if !report.removed { self?.errorMessage = report.summary }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.reload()
        }
    }

    /// Lists the project's done and dropped features that still have a worktree, then asks for confirmation
    /// (`ActiveSheet.cleanUpWorktrees`).
    func requestWorktreeCleanup(projectId: Int64) {
        let coordinator = coordinator
        Task { [weak self] in
            do {
                let plan = try await coordinator.planWorktreeCleanup(projectId: projectId)
                self?.activeSheet = .cleanUpWorktrees(plan)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// Removes the plan's removable worktrees (each checked again first). Says which were kept after all, and why.
    func cleanUpWorktrees(_ plan: WorktreeCleanupPlan) {
        let coordinator = coordinator
        Task { [weak self] in
            let reports = await coordinator.cleanUpWorktrees(plan)
            let kept = reports.filter { !$0.removed }
            if !kept.isEmpty {
                self?.errorMessage = kept.map { "#\($0.id): \($0.summary)" }.joined(separator: "\n\n")
            }
            self?.reload()
        }
    }

    // MARK: - Merging

    /// Why Merge can't start for the feature, or nil if it can: it must be in Review with a PR that isn't known to be
    /// merged or closed. Whether the PR can actually merge is read when the confirmation opens.
    func mergeRefusal(_ featureId: Int64) -> String? {
        guard let feature = feature(id: featureId) else { return "Feature #\(featureId) no longer exists." }
        if feature.status != .review { return "Only features in Review can be merged." }
        if (feature.prUrl ?? "").trimmingCharacters(in: .whitespaces).isEmpty { return "No pull request is recorded." }
        switch feature.prState {
        case .merged: return "The pull request is already merged."
        case .closed: return "The pull request was closed."
        case .open, nil: break
        }
        if coordinator.merging.contains(featureId) { return "It is being merged." }
        return nil
    }

    func canMerge(_ featureId: Int64) -> Bool { mergeRefusal(featureId) == nil }

    /// Opens the merge confirmation (`ActiveSheet.merge`), which reads the PR before offering to merge it.
    func requestMerge(featureId: Int64) {
        if let refusal = mergeRefusal(featureId) {
            errorMessage = refusal
            return
        }
        activeSheet = .merge(featureId)
    }

    /// Auto-merge, a merge queue or a merge GitHub hasn't confirmed yet, as of the last merge or confirmation.
    func pendingMerge(_ featureId: Int64) -> PendingMerge? { coordinator.pendingMerges[featureId] }

    func prepareMerge(featureId: Int64) async throws -> MergePreparation {
        try await coordinator.prepareMerge(featureId: featureId)
    }

    /// Merges after the user confirmed. Throws `MergeFailure` with gh's reason; reloads either way.
    @discardableResult
    func merge(_ preparation: MergePreparation, options: MergeOptions) async throws -> MergeOutcome {
        defer { reload() }
        return try await coordinator.merge(preparation, options: options)
    }

    func cancelAutoMerge(featureId: Int64) async throws {
        defer { reload() }
        try await coordinator.cancelAutoMerge(featureId: featureId)
    }

    /// What the project's repo allows, or nil if `gh` couldn't say.
    func repoMergeSettings(projectId: Int64) async -> RepoMergeSettings? {
        try? await coordinator.repoMergeSettings(projectId: projectId)
    }

    /// Opens Send Back with `note` prefilled.
    func requestSendBack(featureId: Int64, note: String = "") {
        activeSheet = .sendBack(featureId, note: note)
    }

    /// Runs a coordinator action, shows its error, and reloads afterwards.
    private func run(
        onFailure: (@MainActor () -> Void)? = nil,
        _ action: @escaping @MainActor (ExecutionCoordinator) async throws -> Void
    ) {
        let coordinator = coordinator
        Task { [weak self] in
            do {
                try await action(coordinator)
            } catch {
                self?.errorMessage = error.localizedDescription
                onFailure?()
            }
            self?.reload()
        }
    }

    // MARK: - Helpers

    enum AddProjectError: Error, Equatable, LocalizedError {
        case notARepository(folder: String)

        var errorDescription: String? {
            switch self {
            case .notARepository(let folder): "\(folder) isn't a git repository."
            }
        }
    }

    @discardableResult
    private func attempt<T>(_ body: () throws -> T) -> T? {
        do {
            return try body()
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}
