import AppKit
import ForemanStore
import Foundation
import SwiftUI

@main
struct ForemanApp: App {
    /// Built once at launch; a database that won't open shows an error window instead.
    @State private var launch = LaunchState.make()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage(MenuBarSettings.enabledKey) private var showsMenuBarExtra = true

    /// The menu bar item exists only with a model to show.
    ///
    /// SwiftUI writes the value back as it updates the scene, so only a change is stored: storing the same value
    /// invalidates the app's scenes again, for ever.
    private var menuBarInserted: Binding<Bool> {
        guard case .ready = launch else { return .constant(false) }
        return Binding(
            get: { showsMenuBarExtra },
            set: { if $0 != showsMenuBarExtra { showsMenuBarExtra = $0 } })
    }

    var body: some Scene {
        Window("Foreman", id: "main") {
            switch launch {
            case .ready(let model):
                RootView(model: model)
                    .frame(minWidth: 900, minHeight: 560)
            case .testHost:
                Text("Hosting tests")
            case .failed(let message):
                ContentUnavailableView(
                    "Foreman couldn't open its database", systemImage: "exclamationmark.triangle",
                    description: Text(message))
                    .frame(minWidth: 480, minHeight: 300)
            }
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            if case .ready(let model) = launch {
                ForemanCommands(model: model)
            }
        }

        MenuBarExtra(isInserted: menuBarInserted) {
            if case .ready(let model) = launch {
                MenuBarMenu(model: model)
            }
        } label: {
            if case .ready(let model) = launch {
                MenuBarLabel(model: model) { delegate.hasMenuBarExtra = true }
            }
        }

        Settings {
            SettingsView(databasePath: launch.databasePath, configuration: launch.configuration)
        }
    }
}

enum LaunchState {
    case ready(AppModel)
    case failed(String)
    /// Running as the unit tests' host: open no database (the tests make their own on temp files).
    case testHost

    /// Whether this process hosts XCTest / Swift Testing bundles.
    static var isTestHost: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil || NSClassFromString("XCTestCase") != nil
    }

    @MainActor
    static func make() -> LaunchState {
        if isTestHost { return .testHost }
        do {
            return .ready(try AppModel.launch())
        } catch {
            return .failed("\(DatabaseLocation.path()): \(error.localizedDescription)")
        }
    }

    @MainActor
    var databasePath: String {
        if case .ready(let model) = self { return model.store.path }
        return DatabaseLocation.path()
    }

    @MainActor
    var configuration: AppConfiguration? {
        if case .ready(let model) = self { return model.configuration }
        return nil
    }
}

/// Menu commands. They read the model directly (the app has one window).
struct ForemanCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Feature…") {
                model.activeSheet = .newFeature(projectId: model.defaultProjectIdForNewFeature)
                model.showMainWindow()
            }
                .keyboardShortcut("n")
                .disabled(model.projects.isEmpty)
            Button("Add Project…") { model.addProjectWithPanel() }
                .keyboardShortcut("n", modifiers: [.command, .option])
        }
        CommandMenu("Feature") {
            let count = model.featureSelection.count
            Button(count > 1 ? "Execute \(count)" : "Execute") { model.executeSelection() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!model.canExecute(selection: model.featureSelection))
            Divider()
            Button("Reload") { model.reload() }
                .keyboardShortcut("r")
            Button("Check Pull Requests Now") { model.checkPullRequestsNow() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!model.canCheckPullRequestsNow)
        }
    }
}

/// Keeps Foreman running (liveness, PR polling, notifications) after its window closes, while the menu bar item is
/// there to bring it back. Without it, closing the window quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the menu bar item is up.
    var hasMenuBarExtra = false
    var defaults = UserDefaults.standard

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(hasMenuBarExtra && MenuBarSettings.isEnabled(in: defaults))
    }
}
