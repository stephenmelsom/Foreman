import SwiftUI

/// Review → In Progress with a "changes requested" note.
struct SendBackSheet: View {
    let model: AppModel
    let featureId: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var note: String

    init(model: AppModel, featureId: Int64, note: String = "") {
        self.model = model
        self.featureId = featureId
        _note = State(initialValue: note)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send Back for Changes")
                .font(.headline)
            Text("\(model.feature(id: featureId)?.title ?? "This feature") goes back to In Progress. The note tells the session what to change.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("What needs changing?", text: $note, axis: .vertical)
                .lineLimit(3...8)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Send Back") {
                    model.sendBack(featureId: featureId, note: note)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
