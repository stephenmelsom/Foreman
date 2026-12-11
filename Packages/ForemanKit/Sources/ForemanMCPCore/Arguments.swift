import Foundation
import ForemanStore

/// A tool call that can't be carried out. The message goes back to Claude as the tool's error text.
public struct ToolError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Typed access to a tool's arguments, with clear errors for wrong types.
struct Arguments {
    let values: [String: JSONValue]

    init(_ values: [String: JSONValue]) {
        // Treat explicit nulls as absent.
        self.values = values.filter { if case .null = $0.value { false } else { true } }
    }

    func has(_ key: String) -> Bool { values[key] != nil }

    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard case .string(let s) = value else { throw ToolError("`\(key)` must be a string, not \(value.typeName).") }
        return s
    }

    /// A string that must be present and not blank.
    func requiredString(_ key: String) throws -> String {
        guard let s = try string(key) else { throw ToolError("`\(key)` is required.") }
        guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("`\(key)` must not be empty.")
        }
        return s
    }

    /// An integer, also accepted as an integral double or a numeric string.
    func int(_ key: String) throws -> Int64? {
        guard let value = values[key] else { return nil }
        switch value {
        case .int(let i): return i
        case .double(let d) where d.rounded() == d && abs(d) < 9e15: return Int64(d)
        case .string(let s):
            if let i = Int64(s.trimmingCharacters(in: .whitespaces)) { return i }
        default: break
        }
        throw ToolError("`\(key)` must be an integer, not \(value.typeName).")
    }

    /// Feature ids: one integer or an array of them. Nil when absent.
    func ids(_ key: String) throws -> [Int64]? {
        guard let value = values[key] else { return nil }
        let items: [JSONValue]
        if case .array(let array) = value { items = array } else { items = [value] }
        return try items.map { item in
            guard let id = try? Arguments(["id": item]).int("id") else {
                throw ToolError("`\(key)` must be feature ids (integers).")
            }
            return id
        }
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        switch value {
        case .bool(let b): return b
        case .string(let s):
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: break
            }
        default: break
        }
        throw ToolError("`\(key)` must be true or false, not \(value.typeName).")
    }

    /// An effort level. Nil when absent; `.some(nil)` when passed blank (clear the setting).
    func effort(_ key: String) throws -> ClaudeEffort?? {
        guard let raw = try string(key) else { return nil }
        do {
            return .some(try ClaudeEffort.parse(raw))
        } catch let error as ClaudeEffort.InvalidEffort {
            throw ToolError("`\(key)`: \(error.errorDescription ?? "unknown effort")")
        }
    }

    func status(_ key: String) throws -> FeatureStatus? {
        guard let raw = try string(key) else { return nil }
        return try Self.parseStatus(raw, key: key)
    }

    /// One status or an array of them.
    func statuses(_ key: String) throws -> Set<FeatureStatus>? {
        guard let value = values[key] else { return nil }
        switch value {
        case .string(let s): return [try Self.parseStatus(s, key: key)]
        case .array(let items):
            var out: Set<FeatureStatus> = []
            for item in items {
                guard case .string(let s) = item else {
                    throw ToolError("`\(key)` items must be strings, not \(item.typeName).")
                }
                out.insert(try Self.parseStatus(s, key: key))
            }
            return out
        default:
            throw ToolError("`\(key)` must be a status string or an array of them, not \(value.typeName).")
        }
    }

    static func parseStatus(_ raw: String, key: String) throws -> FeatureStatus {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard let status = FeatureStatus(rawValue: trimmed) else {
            let valid = FeatureStatus.allCases.map(\.rawValue).joined(separator: ", ")
            throw ToolError("`\(key)`: unknown status \"\(raw)\". Valid statuses: \(valid).")
        }
        return status
    }
}
