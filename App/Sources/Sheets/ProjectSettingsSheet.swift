import AppKit
import ForemanStore
import SwiftUI

struct ProjectSettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// A copy edited locally and written on Save. Seeded once from the project passed in.
    @State private var project: Project

    init(model: AppModel, project: Project) {
        self.model = model
        _project = State(initialValue: project)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $project.name)
                    LabeledContent("Repository") {
                        HStack(spacing: 6) {
                            Text(project.repoPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            Button("Reveal in Finder", systemImage: "arrow.right.circle") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.repoPath)])
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Reveal in Finder")
                        }
                    }
                }

                Section("Sessions") {
                    Toggle("Run each feature in its own worktree", isOn: $project.useWorktree)
                    LabeledContent("Extra claude arguments") {
                        TextField("Extra claude arguments", text: $project.extraClaudeArgs, prompt: Text("--model opus"))
                            .labelsHidden()
                            .font(.body.monospaced())
                            .multilineTextAlignment(.trailing)
                    }
                    Stepper(value: $project.maxParallel, in: 1...16) {
                        LabeledContent("Max parallel sessions", value: "\(project.maxParallel)")
                    }
                }

                Section {
                    Picker("Done when", selection: $project.doneKind) {
                        ForEach(DoneKind.allCases, id: \.self) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    SheetTextEditor(text: $project.doneChecklist, minHeight: 110)
                } header: {
                    HStack {
                        Text("Definition of Done")
                        Spacer()
                        Button("Reset to Default") { project.doneChecklist = Project.defaultDoneChecklist }
                            .buttonStyle(.link)
                            .disabled(project.doneChecklist == Project.defaultDoneChecklist)
                    }
                } footer: {
                    Text("Every session sees this checklist. \(footer)")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            SheetButtons {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.updateProject(project)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(project.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .frame(width: 540, height: 640)
    }

    private var footer: String {
        switch project.doneKind {
        case .pr: "Features can't move to Review or Done until a PR URL is recorded."
        case .commit: "Features can't move to Review or Done until a branch is recorded."
        case .manual: "Foreman doesn't check anything; you decide."
        }
    }
}
