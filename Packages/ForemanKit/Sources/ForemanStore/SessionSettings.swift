import Foundation

/// The levels a session setting can be set at, highest precedence first.
public enum SettingLevel: String, Sendable, CaseIterable, Hashable {
    /// The feature's own override.
    case feature
    /// A bulk Execute's override for the batch.
    case batch
    /// The project's default.
    case project
    /// The app's global default (Settings).
    case global

    public var title: String {
        switch self {
        case .feature: "Feature"
        case .batch: "Batch"
        case .project: "Project default"
        case .global: "Global default"
        }
    }
}

/// One setting's value at each level. `resolved` is the value of the highest level that sets it (feature > batch >
/// project > global), or nil when none does. The reusable layering for every per-session setting.
public struct SettingLayers<Value: Sendable & Hashable>: Sendable, Hashable {
    public var feature: Value?
    public var batch: Value?
    public var project: Value?
    public var global: Value?

    public init(feature: Value? = nil, batch: Value? = nil, project: Value? = nil, global: Value? = nil) {
        self.feature = feature
        self.batch = batch
        self.project = project
        self.global = global
    }

    public subscript(level: SettingLevel) -> Value? {
        switch level {
        case .feature: feature
        case .batch: batch
        case .project: project
        case .global: global
        }
    }

    /// The winning level and its value.
    public var winner: (level: SettingLevel, value: Value)? {
        for level in SettingLevel.allCases {
            if let value = self[level] { return (level, value) }
        }
        return nil
    }

    public var resolved: Value? { winner?.value }

    /// What applies when the levels from `level` up are unset: the first value set *below* `level`.
    public func inherited(below level: SettingLevel) -> (level: SettingLevel, value: Value)? {
        let all = SettingLevel.allCases
        guard let index = all.firstIndex(of: level) else { return nil }
        for lower in all[(index + 1)...] {
            if let value = self[lower] { return (lower, value) }
        }
        return nil
    }
}

/// The settings a session is launched with, at one level (some may be unset) or resolved.
public struct SessionSettings: Sendable, Hashable, Codable {
    /// `--model`: an alias (`opus`) or a full model id. Nil: unset.
    public var model: String?
    /// `--effort`. Nil: unset.
    public var effort: ClaudeEffort?
    /// Which subagents the session may start. Nil: unset (no flags, as `.allowed`).
    public var subagents: SubagentPolicy?

    public init(model: String? = nil, effort: ClaudeEffort? = nil, subagents: SubagentPolicy? = nil) {
        self.model = ClaudeModel.normalise(model)
        self.effort = effort
        self.subagents = subagents
    }

    public static let none = SessionSettings()

    public var isEmpty: Bool { model == nil && effort == nil && subagents == nil }

    /// Each setting resolved independently through `SettingLayers`: feature > batch > project > global.
    public static func resolve(
        feature: SessionSettings, batch: SessionSettings = .none, project: SessionSettings,
        global: SessionSettings = .none
    ) -> SessionSettings {
        SessionSettings(
            model: SettingLayers(feature: feature.model, batch: batch.model, project: project.model, global: global.model)
                .resolved,
            effort: SettingLayers(
                feature: feature.effort, batch: batch.effort, project: project.effort, global: global.effort
            ).resolved,
            subagents: SettingLayers(
                feature: feature.subagents, batch: batch.subagents, project: project.subagents,
                global: global.subagents
            ).resolved)
    }
}

extension Project {
    /// The project's defaults for its sessions.
    public var sessionSettings: SessionSettings { SessionSettings(model: model, effort: effort, subagents: subagents) }
}

extension Feature {
    /// The feature's own overrides.
    public var sessionSettings: SessionSettings { SessionSettings(model: model, effort: effort, subagents: subagents) }
}

extension Run {
    /// What the session was started with.
    public var sessionSettings: SessionSettings { SessionSettings(model: model, effort: effort, subagents: subagents) }
}
