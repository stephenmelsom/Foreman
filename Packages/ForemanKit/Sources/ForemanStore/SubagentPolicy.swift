import Foundation
import GRDB

/// Which subagents (the Agent tool) a session may start. A per-session setting, layered like the model.
public struct SubagentPolicy: Sendable, Hashable {
    public enum Mode: String, Sendable, CaseIterable, Hashable {
        /// No flags: claude's own behaviour.
        case allowed
        /// The Agent tool is denied (`--disallowedTools Agent`).
        case off
        /// Only the listed subagent types; the rest are denied where Foreman knows them, and advised against.
        case only

        public var title: String {
            switch self {
            case .allowed: "Allowed"
            case .off: "Off"
            case .only: "Only these types"
            }
        }
    }

    public var mode: Mode
    /// The allowed subagent types, for `.only` (empty otherwise): trimmed, without duplicates, in the given order.
    public var types: [String]

    public init(mode: Mode, types: [String] = []) {
        self.mode = mode
        self.types = mode == .only ? Self.normaliseTypes(types) : []
    }

    public static let allowed = SubagentPolicy(mode: .allowed)
    public static let off = SubagentPolicy(mode: .off)
    public static func only(_ types: [String]) -> SubagentPolicy { SubagentPolicy(mode: .only, types: types) }

    /// Whether the session can't start any subagent: `.off`, or `.only` with no types.
    public var deniesAll: Bool { mode == .off || (mode == .only && types.isEmpty) }

    /// `allowed`, `off` or `only:Explore,Plan`: how it is stored and how the MCP tools take it.
    public var storageValue: String {
        switch mode {
        case .allowed, .off: mode.rawValue
        case .only: "only:" + types.joined(separator: ",")
        }
    }

    /// Parses `storageValue`'s form (case-insensitive mode, `only` with or without types). Nil for nil or blank;
    /// throws `InvalidPolicy` for anything else.
    public static func parse(_ text: String?) throws -> SubagentPolicy? {
        guard let trimmed = ClaudeModel.normalise(text) else { return nil }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let head = parts[0]
        let tail = parts.count > 1 ? parts[1] : nil
        guard let mode = Mode(rawValue: head.trimmingCharacters(in: .whitespaces).lowercased()),
            mode == .only || tail == nil
        else { throw InvalidPolicy(value: trimmed) }
        return SubagentPolicy(mode: mode, types: parseTypes(tail ?? ""))
    }

    /// A comma-separated list of types, as typed into a field.
    public static func parseTypes(_ text: String) -> [String] {
        normaliseTypes(text.split(separator: ",").map(String.init))
    }

    /// Short, for summaries: `Allowed`, `Off`, `Only Explore, Plan` (`Only (none)` for an empty list).
    public var summary: String {
        switch mode {
        case .allowed, .off: mode.title
        case .only: "Only " + (types.isEmpty ? "(none)" : types.joined(separator: ", "))
        }
    }

    /// Types trimmed, blank ones and repeats (ignoring case) dropped. Commas and parentheses can't be part of a type
    /// (they separate types and close `Agent(…)` rules), so they are removed.
    static func normaliseTypes(_ types: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for type in types {
            let cleaned = type.filter { !",()".contains($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, seen.insert(cleaned.lowercased()).inserted else { continue }
            out.append(cleaned)
        }
        return out
    }

    public struct InvalidPolicy: Error, LocalizedError, Equatable, Sendable {
        public let value: String
        public init(value: String) { self.value = value }
        public var errorDescription: String? {
            "Unknown subagent policy \"\(value)\". Use allowed, off, or only:<type>,<type>."
        }
    }
}

/// Stored as its `storageValue` text (and encoded as that string in JSON).
extension SubagentPolicy: Codable {
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let policy = try Self.parse(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "blank policy"))
        }
        self = policy
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

extension SubagentPolicy: DatabaseValueConvertible {
    public var databaseValue: DatabaseValue { storageValue.databaseValue }

    public static func fromDatabaseValue(_ dbValue: DatabaseValue) -> SubagentPolicy? {
        guard let text = String.fromDatabaseValue(dbValue) else { return nil }
        return (try? parse(text)) ?? nil
    }
}

/// A project's custom agent definitions: the JSON object `claude --agents` takes, `{"name": {"description": …,
/// "prompt": …, …}, …}`.
public enum CustomAgents {
    /// The agent names `json` defines, sorted; none if it is blank. Throws `Invalid` if it isn't a JSON object of
    /// objects that each have a string `description` and `prompt`, or a name is blank or starts with `-`.
    @discardableResult
    public static func validate(_ json: String) throws -> [String] {
        guard let object = try parse(json) else { return [] }
        var names: [String] = []
        for (name, value) in object {
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw Invalid("An agent's name is blank.") }
            guard !name.hasPrefix("-") else { throw Invalid("Agent \"\(name)\": a name can't start with \"-\".") }
            guard !name.contains(where: { ",()".contains($0) }) else {
                throw Invalid("Agent \"\(name)\": a name can't contain commas or parentheses.")
            }
            guard let definition = value as? [String: Any] else {
                throw Invalid("Agent \"\(name)\" must be an object with \"description\" and \"prompt\".")
            }
            for key in ["description", "prompt"] {
                guard let text = definition[key] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty
                else { throw Invalid("Agent \"\(name)\" needs a \"\(key)\" string.") }
            }
            names.append(name)
        }
        return names.sorted()
    }

    /// The names `json` defines, or none if it is blank or invalid.
    public static func names(_ json: String) -> [String] { (try? validate(json)) ?? [] }

    /// `json` on one line with sorted keys, every control or format character inside a string escaped as `\uXXXX`
    /// (so it can be typed into a shell without changing its meaning). Nil if blank or not valid.
    public static func compact(_ json: String) -> String? {
        guard (try? validate(json)) != nil, let object = try? parse(json),
            let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                out += String(format: "\\u%04x", scalar.value)
            default:
                if scalar.value == 0x7F { out += "\\u007f" } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out
    }

    /// The top-level object, or nil if `json` is blank.
    static func parse(_ json: String) throws -> [String: Any]? {
        guard !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [])
        } catch let error as NSError {
            let detail = error.userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            throw Invalid("Not valid JSON: \(detail)")
        }
        guard let object = value as? [String: Any] else {
            throw Invalid("Must be a JSON object of agents, like {\"reviewer\": {\"description\": …, \"prompt\": …}}.")
        }
        return object
    }

    public struct Invalid: Error, LocalizedError, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}
