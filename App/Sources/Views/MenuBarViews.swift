import AppKit
import ForemanStore
import SwiftUI

/// The menu bar item: a count beside the icon when something needs the user.
///
/// It outlives the main window, so it also starts the model and keeps the way back to the window.
struct MenuBarLabel: View {
    let model: AppModel
    let onAppear: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let count = MenuBarSummary(model: model).needsYou.count
        HStack {
            Image(systemName: count > 0 ? "exclamationmark.square.fill" : "square.stack.3d.up")
            if count > 0 { Text("\(count)") }
        }
        .accessibilityLabel(count > 0 ? "Foreman, \(count) need you" : "Foreman")
        .task {
            onAppear()
            model.openMainWindow = { [openWindow] in openWindow(id: "main") }
            model.start()
        }
    }
}

/// The menu: what needs the user, what's running, what's waiting for review and how much is queued.
struct MenuBarMenu: View {
    let model: AppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        let summary = MenuBarSummary(model: model)

        if !summary.needsYou.isEmpty {
            Section("Needs You") {
                ForEach(summary.needsYou) { item in
                    Button {
                        model.reveal(featureId: item.id)
                    } label: {
                        Label(MenuBarSummary.title(item.feature), systemImage: symbol(for: item.need))
                        Text(subtitle(for: item.need))
                    }
                }
            }
        }

        Section("Running") {
            if summary.running.isEmpty {
                Text("No running sessions")
            }
            ForEach(summary.running, id: \.key) { feature in
                Button {
                    model.focus(featureId: feature.key) { model.showMainWindow() }
                } label: {
                    Label(MenuBarSummary.title(feature), systemImage: "terminal")
                    Text("Focus")
                }
            }
        }

        if !summary.review.isEmpty {
            Section("Review") {
                ForEach(summary.review, id: \.key) { feature in
                    let url = MenuBarSummary.pullRequestURL(feature)
                    Button {
                        if let url {
                            openURL(url)
                        } else {
                            model.reveal(featureId: feature.key)
                        }
                    } label: {
                        Label(MenuBarSummary.title(feature), systemImage: "eye")
                        if url != nil { Text("Open pull request") }
                    }
                }
            }
        }

        // The sections above end with their own separator.
        Text("\(summary.queuedCount) queued")
        Divider()
        Button("Open Foreman") { model.showMainWindow() }
        SettingsLink { Text("Settings…") }
        Button("Quit Foreman") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func symbol(for need: MenuBarSummary.Need) -> String {
        switch need {
        case .question: "questionmark.bubble"
        case .stalled: "exclamationmark.triangle"
        }
    }

    private func subtitle(for need: MenuBarSummary.Need) -> String {
        switch need {
        case .question(let body): MenuBarSummary.shortened(body, limit: 60)
        case .stalled: "Session ended while in progress"
        }
    }
}
