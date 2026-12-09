import ForemanStore
import Foundation
import SwiftUI

@main
struct ForemanApp: App {
    /// Built once at launch; a database that won't open shows an error window instead.
    @State private var launch = LaunchState.make()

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
            Button("New Feature…") { model.activeSheet = .newFeature(projectId: model.defaultProjectIdForNewFeature) }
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
        }
    }
}
