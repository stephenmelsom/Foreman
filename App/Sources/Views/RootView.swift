import ForemanLaunch
import ForemanStore
import SwiftUI

/// The main window: sidebar, feature list, detail; plus every sheet and alert.
struct RootView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } content: {
            FeatureListView(model: model)
                .navigationSplitViewColumnWidth(min: 320, ideal: 420, max: 640)
        } detail: {
            DetailColumn(model: model)
        }
        .task {
            model.openMainWindow = { [openWindow] in openWindow(id: "main") }
            model.start()
        }
        .sheet(item: $model.activeSheet) { sheet in
            SheetContent(model: model, sheet: sheet)
        }
        .alert("Definition of Done Not Met", item: $model.pendingOverride) { override in
            Button("Mark Anyway") { model.confirmOverride(override) }
            Button("Cancel", role: .cancel) {}
        } message: { override in
            Text(override.message)
        }
        .alert("Feature Is Blocked", item: $model.pendingBlockedExecute) { pending in
            Button("Execute Anyway") { model.confirmBlockedExecute(pending) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
        .alert("Foreman", item: $model.errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }
}

/// The detail column: one feature, a multi-selection summary, or a placeholder.
private struct DetailColumn: View {
    let model: AppModel

    var body: some View {
        if model.featureSelection.count > 1 {
            MultiSelectionView(model: model, features: model.selectedFeatures)
        } else if let detail = model.selectedDetail, let id = detail.feature.id {
            FeatureDetailView(model: model, detail: detail)
                .id(id)
        } else {
            ContentUnavailableView("No Feature Selected", systemImage: "square.stack.3d.up",
                description: Text("Select a feature to see its spec, runs and notes."))
        }
    }
}

private struct SheetContent: View {
    let model: AppModel
    let sheet: ActiveSheet

    var body: some View {
        switch sheet {
        case .newFeature(let projectId):
            NewFeatureSheet(model: model, initialProjectId: projectId)
        case .projectSettings(let id):
            if let project = model.project(id: id) {
                ProjectSettingsSheet(model: model, project: project)
            }
        case .bulkExecute(let plan):
            BulkExecuteSheet(model: model, plan: plan)
        case .sendBack(let id, let note):
            SendBackSheet(model: model, featureId: id, note: note)
        case .merge(let id):
            MergeSheet(model: model, featureId: id)
        case .cleanUpWorktrees(let plan):
            WorktreeCleanupSheet(model: model, plan: plan)
        }
    }
}
