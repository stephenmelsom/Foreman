import ForemanStore
import SwiftUI

struct NewFeatureSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var projectId: Int64?
    @State private var title = ""
    @State private var spec = ""
    @State private var acceptance = ""
    @State private var priority = 0
    @State private var status: FeatureStatus = .idea
    @State private var modelText = ""
    @State private var effort: ClaudeEffort?

    /// `initialProjectId` seeds the picker once; later changes to it are ignored.
    init(model: AppModel, initialProjectId: Int64?) {
        self.model = model
        _projectId = State(initialValue: initialProjectId ?? model.projects.first?.id)
    }

    private var canCreate: Bool {
        projectId != nil && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Project", selection: $projectId) {
                    ForEach(model.projects, id: \.id) { project in
                        Text(project.name).tag(project.id)
                    }
                }
                TextField("Title", text: $title, prompt: Text("What should be built?"))
                Picker("Status", selection: $status) {
                    Text(FeatureStatus.idea.title).tag(FeatureStatus.idea)
                    Text(FeatureStatus.ready.title).tag(FeatureStatus.ready)
                }
                .pickerStyle(.segmented)
                Stepper(value: $priority, in: 0...9) {
                    LabeledContent("Priority", value: priority == 0 ? "Normal" : "\(priority)")
                }
                let layers = model.settingLayers(feature: nil, projectId: projectId)
                LabeledContent("Model") {
                    ModelField(text: $modelText, placeholder: inheritedPrompt(layers.model, below: .feature) { $0 })
                }
                LabeledContent("Effort") {
                    EffortPicker(
                        effort: $effort, placeholder: inheritedPrompt(layers.effort, below: .feature, describe: \.rawValue))
                }
                Section("Spec") {
                    SheetTextEditor(text: $spec, minHeight: 120)
                }
                Section("Acceptance Criteria") {
                    SheetTextEditor(text: $acceptance, minHeight: 70)
                }
            }
            .formStyle(.grouped)

            SheetButtons {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
            }
        }
        .frame(width: 520, height: 620)
    }

    private func create() {
        guard let projectId, canCreate else { return }
        model.createFeature(
            projectId: projectId, title: title.trimmingCharacters(in: .whitespacesAndNewlines), body: spec,
            acceptance: acceptance, priority: priority, status: status,
            settings: SessionSettings(model: modelText, effort: effort))
        dismiss()
    }
}

/// A bordered monospaced editor for sheet forms.
struct SheetTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat

    var body: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .frame(minHeight: minHeight)
            .scrollContentBackground(.hidden)
    }
}

/// The trailing button row at the bottom of a sheet.
struct SheetButtons<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack {
            Spacer()
            content
        }
        .padding()
    }
}
