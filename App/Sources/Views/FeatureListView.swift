import ForemanLaunch
import ForemanStore
import SwiftUI

/// The middle column: the selection's features grouped by status.
struct FeatureListView: View {
    @Bindable var model: AppModel

    var body: some View {
        let sections = model.sections
        let showProject = (model.sidebarSelection ?? .allFeatures).isCrossProject
        let names = model.projectNames

        List(selection: $model.featureSelection) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.features, id: \.key) { feature in
                        FeatureRow(
                            feature: feature,
                            projectName: showProject ? names[feature.projectId] : nil,
                            isLive: model.isLive(feature.key),
                            isQueued: model.isQueued(feature.key),
                            isStalled: model.isStalled(feature),
                            pendingMerge: model.pendingMerge(feature.key),
                            blockedBy: model.pendingBlockers(feature.key),
                            hasActivity: model.hasRecentActivity(feature.key))
                    }
                } header: {
                    SectionHeader(status: section.status, count: section.features.count)
                }
            }
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            if !ids.isEmpty {
                Button(ids.count > 1 ? "Execute \(ids.count)" : "Execute") {
                    model.requestExecute(featureIds: model.features.map(\.key).filter(ids.contains))
                }
                .disabled(!model.canExecute(selection: ids))
                if ids.count == 1, let id = ids.first {
                    Divider()
                    if model.feature(id: id)?.status == .review {
                        Button("Merge…") { model.requestMerge(featureId: id) }
                            .disabled(!model.canMerge(id))
                        Button("Send Back…") { model.requestSendBack(featureId: id) }
                    }
                    if model.feature(id: id)?.status.isClosed == true, model.hasWorktree(id) {
                        Button("Clean Up Worktree") { model.cleanUpWorktree(featureId: id) }
                            .disabled(model.worktreeCleanupRefusal(id) != nil)
                    }
                    Button("Drop") { model.drop(featureId: id) }
                }
            }
        }
        .overlay {
            if sections.isEmpty { EmptyListView(model: model) }
        }
        .searchable(text: $model.searchText, prompt: "Search features")
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if let error = model.bannerError {
                    ErrorBanner(message: error) { model.dismissBannerError() }
                }
                if case .project(let id) = model.sidebarSelection, let totals = model.projectTotals[id] {
                    ProjectTotalsBar(totals: totals)
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItemGroup {
                Button {
                    model.activeSheet = .newFeature(projectId: model.defaultProjectIdForNewFeature)
                } label: {
                    Label("New Feature", systemImage: "plus")
                }
                .help("New Feature (⌘N)")
                .disabled(model.projects.isEmpty)

                let count = model.featureSelection.count
                Button {
                    model.executeSelection()
                } label: {
                    Label(count > 1 ? "Execute \(count)" : "Execute", systemImage: "play.fill")
                }
                .help(count > 1 ? "Execute \(count) features (⇧⌘↩)" : "Execute (⇧⌘↩)")
                .disabled(!model.canExecute(selection: model.featureSelection))
            }
        }
    }

    private var title: String {
        switch model.sidebarSelection ?? .allFeatures {
        case .allFeatures: "All Features"
        case .needsYou: "Needs You"
        case .reviewQueue: "Review Queue"
        case .running: "Running"
        case .project(let id): model.project(id: id)?.name ?? "Project"
        }
    }
}

/// What all of a project's runs used. It sits in a `safeAreaBar`, whose scroll edge effect is its backdrop: a
/// material background of its own would spread up under the toolbar and only be as wide as the text.
private struct ProjectTotalsBar: View {
    let totals: RunTotals

    var body: some View {
        if totals.summary != nil {
            UsageRow(title: "All \(totals.runs) \(totals.runs == 1 ? "run" : "runs")", totals: totals)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
        }
    }
}

private struct SectionHeader: View {
    let status: FeatureStatus
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: Theme.symbol(for: status))
                .foregroundStyle(Theme.color(for: status))
            Text(status.title)
            Text("\(count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

struct FeatureRow: View {
    let feature: Feature
    let projectName: String?
    let isLive: Bool
    let isQueued: Bool
    let isStalled: Bool
    var pendingMerge: PendingMerge? = nil
    /// Blockers that aren't done yet.
    var blockedBy: [Int64] = []
    let hasActivity: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(hasActivity ? Theme.activity : .clear)
                .frame(width: 7, height: 7)
                .help(hasActivity ? "New note in the last 5 minutes" : "")
                .accessibilityHidden(!hasActivity)
                .accessibilityLabel("Recent activity")
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(feature.title)
                        .lineLimit(1)
                    PriorityIndicator(priority: feature.priority)
                }
                HStack(spacing: 6) {
                    Text("#\(feature.key)")
                        .monospacedDigit()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let projectName {
                        ProjectTag(id: feature.projectId, name: projectName)
                    }
                }
            }
            Spacer(minLength: 4)
            if feature.status == .review, feature.prUrl != nil {
                PRSignalBadges(signals: feature.prSignals, compact: true)
            }
            if !blockedBy.isEmpty {
                TagBadge.blocked
                    .help("Waiting on \(BatchPlan.list(blockedBy)). A bulk Execute queues it until they're done.")
            }
            if isLive { TagBadge.live }
            if isQueued { TagBadge.queued }
            if isStalled {
                TagBadge.stalled
                    .help("The session ended while the feature is in progress. Resume it, or send it back to Ready.")
            }
            if let pendingMerge { TagBadge.pendingMerge(pendingMerge) }
            StatusPill(status: feature.status)
        }
        .padding(.vertical, 2)
    }
}

private struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .padding(10)
        // A ShapeStyle background reaches into the safe area by default: in the top bar that tints the toolbar.
        .background(Theme.warningBackground, ignoresSafeAreaEdges: [])
    }
}

private struct EmptyListView: View {
    let model: AppModel

    var body: some View {
        if model.projects.isEmpty {
            ContentUnavailableView {
                Label("No Projects", systemImage: "folder.badge.plus")
            } description: {
                Text("Add a repository to start tracking its features.")
            } actions: {
                Button("Add Project…") { model.addProjectWithPanel() }
            }
        } else if !model.searchText.isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else {
            ContentUnavailableView("No Features", systemImage: "square.stack.3d.up",
                description: Text(emptyDescription))
        }
    }

    private var emptyDescription: String {
        switch model.sidebarSelection ?? .allFeatures {
        case .needsYou: "No session is waiting for an answer."
        case .reviewQueue: "Nothing is waiting for review."
        case .running: "No sessions are running."
        default: "Press ⌘N to add one."
        }
    }
}
