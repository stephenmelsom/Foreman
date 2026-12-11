import ForemanLaunch
import ForemanStore
import SwiftUI

/// The feature's dependencies: the features it is blocked by (editable) and the ones it blocks.
/// A blocker clears when it is done; until then a bulk Execute holds the feature in the queue.
struct DependenciesSection: View {
    let model: AppModel
    let detail: FeatureDetail

    @State private var isPicking = false

    private var featureId: Int64 { detail.feature.key }

    var body: some View {
        Section {
            if detail.blockedBy.isEmpty && detail.blocks.isEmpty {
                Text("Blocked by nothing.")
                    .foregroundStyle(.secondary)
            }
            if !detail.blockedBy.isEmpty {
                LabeledContent("Blocked by") {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(detail.blockedBy) { blocker in
                            HStack(spacing: 6) {
                                DependencyLink(model: model, ref: blocker, ownProject: detail.feature.projectId)
                                Button {
                                    model.removeBlocker(featureId: featureId, blockedBy: blocker.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("No longer wait on #\(blocker.id)")
                                .accessibilityLabel("Remove blocker #\(blocker.id)")
                            }
                        }
                    }
                }
            }
            if !detail.blocks.isEmpty {
                LabeledContent("Blocks") {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(detail.blocks) { dependent in
                            DependencyLink(model: model, ref: dependent, ownProject: detail.feature.projectId)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("Dependencies")
                Spacer()
                Button("Add Blocker…") { isPicking = true }
                    .buttonStyle(.link)
                    .font(.callout)
                    .help("Make this feature wait until another one is done")
                    .popover(isPresented: $isPicking, arrowEdge: .bottom) {
                        BlockerPicker(model: model, featureId: featureId) { blocker in
                            isPicking = false
                            model.addBlocker(featureId: featureId, blockedBy: blocker)
                        }
                    }
            }
        } footer: {
            if !model.pendingBlockers(featureId).isEmpty {
                Text("A bulk Execute queues this feature and starts it once every blocker is done.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// `#3 Title [project] [status]`; a click selects that feature.
private struct DependencyLink: View {
    let model: AppModel
    let ref: FeatureRef
    let ownProject: Int64

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.reveal(featureId: ref.id)
            } label: {
                Text("#\(ref.id) \(ref.title)")
                    .lineLimit(1)
            }
            .buttonStyle(.link)
            .help("Show #\(ref.id)")
            if ref.projectId != ownProject, let name = model.projectNames[ref.projectId] {
                ProjectTag(id: ref.projectId, name: name)
            }
            StatusPill(status: ref.status)
        }
    }
}

/// A searchable list of the features that may block `featureId` (`AppModel.blockerCandidates`).
private struct BlockerPicker: View {
    let model: AppModel
    let featureId: Int64
    let onPick: (Int64) -> Void

    @State private var search = ""

    var body: some View {
        let terms = FeatureQuery.searchTerms(search)
        let names = model.projectNames
        let candidates = model.blockerCandidates(for: featureId).filter {
            FeatureQuery.matches($0, terms: terms, projectName: names[$0.projectId])
        }
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search features", text: $search)
                .textFieldStyle(.roundedBorder)
            if candidates.isEmpty {
                Text(search.isEmpty ? "No other open features." : "No matching features.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                List(candidates, id: \.key) { candidate in
                    Button {
                        onPick(candidate.key)
                    } label: {
                        HStack(spacing: 6) {
                            Text("#\(candidate.key)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Text(candidate.title)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let name = names[candidate.projectId] {
                                ProjectTag(id: candidate.projectId, name: name)
                            }
                            StatusPill(status: candidate.status)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .frame(height: min(CGFloat(candidates.count) * 28 + 8, 280))
            }
        }
        .padding(12)
        .frame(width: 420)
    }
}
