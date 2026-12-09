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
                    Toggle("Remove a feature's worktree when its PR merges", isOn: $project.cleanUpOnMerge)
                        .help("Uncommitted changes keep it, and so does an open session until its terminal closes.")
                    Toggle("Delete the local branch too, when merged", isOn: $project.deleteMergedBranch)
                        .help("Applies to every worktree cleanup. git branch -d still refuses a branch it can't see merged.")
                    let global = model.settingLayers(feature: nil, projectId: nil)
                    LabeledContent("Model") {
                        ModelField(
                            text: modelBinding,
                            placeholder: inheritedPrompt(global.model, below: .project) { $0 })
                    }
                    LabeledContent("Effort") {
                        EffortPicker(
                            effort: $project.effort,
                            placeholder: inheritedPrompt(global.effort, below: .project, describe: \.rawValue))
                    }
                    LabeledContent("Extra claude arguments") {
                        TextField(
                            "Extra claude arguments", text: $project.extraClaudeArgs, prompt: Text("--add-dir ../shared")
                        )
                        .labelsHidden()
                        .font(.body.monospaced())
                        .multilineTextAlignment(.trailing)
                    }
                    if !shadowedOptions.isEmpty {
                        extraArgsWarning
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
        .frame(width: 540, height: 700)
    }

    /// The project's model as text: empty when unset.
    private var modelBinding: Binding<String> {
        Binding(get: { project.model ?? "" }, set: { project.model = $0 })
    }

    /// `--model` / `--effort` typed into the extra args.
    private var shadowedOptions: [String] {
        ClaudeOptions.settingOptions.filter { ClaudeOptions.contains($0, in: project.extraClaudeArgs) }
    }

    /// The extra args' `--model` / `--effort` are dropped whenever the matching setting is set anywhere, so offer to
    /// move them into the settings.
    private var extraArgsWarning: some View {
        let list = shadowedOptions.joined(separator: " and ")
        return HStack(alignment: .firstTextBaseline) {
            Label(
                "The extra arguments' \(list) is dropped whenever the matching setting is set (here, on the feature, for a batch or in Settings).",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(Theme.warning)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Move to Settings") { moveOptionsToSettings() }
                .controlSize(.small)
                .help("Move \(list) from the extra arguments into the Model and Effort settings")
        }
    }

    /// Moves a `--model` and a valid `--effort` out of the extra args into the fields.
    private func moveOptionsToSettings() {
        let model = ClaudeOptions.extract("--model", fromExtraArgs: project.extraClaudeArgs)
        if model.value != nil {
            project.model = model.value
            project.extraClaudeArgs = model.remaining
        }
        let effort = ClaudeOptions.extract("--effort", fromExtraArgs: project.extraClaudeArgs)
        if let level = (try? ClaudeEffort.parse(effort.value)) ?? nil {
            project.effort = level
            project.extraClaudeArgs = effort.remaining
        }
    }

    private var footer: String {
        switch project.doneKind {
        case .pr: "Features can't move to Review or Done until a PR URL is recorded."
        case .commit: "Features can't move to Review or Done until a branch is recorded."
        case .manual: "Foreman doesn't check anything; you decide."
        }
    }
}
