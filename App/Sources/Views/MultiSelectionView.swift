import ForemanStore
import SwiftUI

/// The detail column for a multi-selection: a summary and "Execute N".
struct MultiSelectionView: View {
    let model: AppModel
    let features: [Feature]

    var body: some View {
        let sections = FeatureQuery.sections(features)
        let names = model.projectNames
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(features.count) Features Selected")
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 6) {
                        ForEach(sections) { section in
                            HStack(spacing: 4) {
                                StatusPill(status: section.status)
                                Text("\(section.features.count)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Execute \(features.count)", systemImage: "play.fill") {
                        model.requestExecute(featureIds: features.map(\.key))
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .help("Plan a bulk Execute (⌘↩)")
                }
                .padding(.vertical, 4)
            }
            Section("Selection") {
                ForEach(features, id: \.key) { feature in
                    HStack {
                        Text(feature.title)
                        Spacer()
                        if let name = names[feature.projectId] {
                            ProjectTag(id: feature.projectId, name: name)
                        }
                        StatusPill(status: feature.status)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
