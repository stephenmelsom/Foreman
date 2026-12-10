import ForemanStore
import SwiftUI

struct SidebarView: View {
    @Bindable var model: AppModel
    @State private var projectToRemove: Project?

    var body: some View {
        List(selection: $model.sidebarSelection) {
            Section {
                Label("All Features", systemImage: "square.stack.3d.up")
                    .tag(SidebarItem.allFeatures)
                Label("Needs You", systemImage: "questionmark.bubble")
                    .badge(model.needsYouCount)
                    .tag(SidebarItem.needsYou)
                Label("Review Queue", systemImage: "eye")
                    .badge(model.reviewCount)
                    .tag(SidebarItem.reviewQueue)
                Label("Running", systemImage: "terminal")
                    .badge(model.runningCount)
                    .tag(SidebarItem.running)
            }

            Section("Projects") {
                ForEach(model.projects, id: \.id) { project in
                    ProjectRow(id: project.id ?? -1, name: project.name, openCount: model.openCount(projectId: project.id ?? -1))
                        .tag(SidebarItem.project(project.id ?? -1))
                        .contextMenu {
                            Button("Settings…") {
                                if let id = project.id { model.activeSheet = .projectSettings(id) }
                            }
                            Button("Execute all Ready") {
                                if let id = project.id { model.executeAllReady(projectId: id) }
                            }
                            Button("Trust in Claude Code…") {
                                if let id = project.id { model.openTrustTab(projectId: id) }
                            }
                            .help("Opens claude in this repo so you can accept its trust dialog, which --worktree sessions need.")
                            Button("Clean Up Closed Worktrees…") {
                                if let id = project.id { model.requestWorktreeCleanup(projectId: id) }
                            }
                            .help("Lists the worktrees of done and dropped features, then removes the clean ones.")
                            Divider()
                            Button("Remove…", role: .destructive) { projectToRemove = project }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button {
                    model.addProjectWithPanel()
                } label: {
                    Label("Add Project", systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Add a project (a repository folder)")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .confirmationDialog("Remove Project?", item: $projectToRemove) { project in
            Button("Remove \(project.name)", role: .destructive) {
                if let id = project.id { model.removeProject(id: id) }
            }
        } message: { project in
            Text("This deletes \(project.name)'s features, notes and runs from Foreman. The repository itself isn't touched.")
        }
    }
}

private struct ProjectRow: View {
    let id: Int64
    let name: String
    let openCount: Int

    var body: some View {
        Label {
            Text(name)
        } icon: {
            Image(systemName: "folder.fill")
                .foregroundStyle(Theme.color(forProject: id))
        }
        .badge(openCount)
    }
}
