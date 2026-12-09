import Foundation

/// The `--model` setting of projects, features, runs and the app's global default.
public enum ClaudeModel {
    /// The aliases the pickers offer. Any other text is passed to `claude --model` as typed (a full model id).
    public static let aliases = ["opus", "sonnet", "haiku", "fable"]

    /// `value` trimmed, or nil when it is nil or blank. Every stored model goes through this, so blank means "none".
    public static func normalise(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// `claude --effort`: the reasoning effort of a session.
public enum ClaudeEffort: String, Codable, Sendable, CaseIterable, Hashable {
    case low, medium, high, xhigh, max

    /// Parses `value` (trimmed, case-insensitive). Nil for nil or blank; throws `invalid` for anything else.
    public static func parse(_ value: String?) throws -> ClaudeEffort? {
        guard let trimmed = ClaudeModel.normalise(value) else { return nil }
        guard let effort = ClaudeEffort(rawValue: trimmed.lowercased()) else { throw InvalidEffort(value: trimmed) }
        return effort
    }

    public struct InvalidEffort: Error, LocalizedError, Equatable, Sendable {
        public let value: String
        public init(value: String) { self.value = value }
        public var errorDescription: String? {
            "Unknown effort \"\(value)\". Valid efforts: \(ClaudeEffort.allCases.map(\.rawValue).joined(separator: ", "))."
        }
    }
}

/// Finds claude options in a project's extra args (shell syntax, as typed in Project Settings).
public enum ClaudeOptions {
    /// Splits `extraArgs` into the text without its `<option> <v>` / `<option>=<v>` words, and the last such value as
    /// the shell would see it (quotes removed). The other words are kept exactly as typed, joined by single spaces.
    /// Without the option, `remaining` is `extraArgs` unchanged. `isLiteral` is false when the shell would expand the
    /// value (`$VAR`, a glob…).
    public static func extract(
        _ option: String, fromExtraArgs extraArgs: String
    ) -> (remaining: String, value: String?, isLiteral: Bool) {
        let words = ShellWords.split(extraArgs)
        var kept: [ShellWords.Word] = []
        var value: String?
        var literal = true
        var found = false
        var index = 0
        while index < words.count {
            let word = words[index]
            if word.value == option {
                found = true
                if index + 1 < words.count {
                    value = words[index + 1].value
                    literal = words[index + 1].isLiteral
                    index += 1
                }
            } else if word.value.hasPrefix(option + "=") {
                found = true
                value = String(word.value.dropFirst(option.count + 1))
                literal = word.isLiteral
            } else {
                kept.append(word)
            }
            index += 1
        }
        guard found else { return (extraArgs, nil, true) }
        return (kept.map(\.raw).joined(separator: " "), ClaudeModel.normalise(value), literal)
    }

    /// Whether `extraArgs` contains `option` (as `option v` or `option=v`) where the shell would see it.
    public static func contains(_ option: String, in extraArgs: String) -> Bool {
        ShellWords.split(extraArgs).contains { $0.value == option || $0.value.hasPrefix(option + "=") }
    }

    /// The options `SessionSettings` sets explicitly, so the extra args' copies are dropped when it does.
    public static let settingOptions = ["--model", "--effort"]
}

/// A small POSIX shell word splitter: enough to find options in a line of arguments as typed, not a full shell.
public enum ShellWords {
    public struct Word: Equatable, Sendable {
        /// The word as typed, quotes included.
        public var raw: String
        /// The word after quote removal.
        public var value: String
        /// Whether the shell would take `value` literally: no unquoted or double-quoted `$` or backtick (expansions),
        /// and no unquoted glob or tilde characters.
        public var isLiteral: Bool
    }

    /// The words of `line`: split on unquoted blanks, with `'…'`, `"…"` and backslash quoting removed in `value`.
    public static func split(_ line: String) -> [Word] {
        var words: [Word] = []
        var raw = ""
        var value = ""
        var literal = true
        var inWord = false
        var chars = Array(line)[...]

        func finish() {
            if inWord { words.append(Word(raw: raw, value: value, isLiteral: literal)) }
            raw = ""
            value = ""
            literal = true
            inWord = false
        }

        while let c = chars.popFirst() {
            switch c {
            case " ", "\t", "\n", "\r":
                finish()
            case "'":
                inWord = true
                raw.append(c)
                while let q = chars.popFirst() {
                    raw.append(q)
                    if q == "'" { break }
                    value.append(q)
                }
            case "\"":
                inWord = true
                raw.append(c)
                while let q = chars.popFirst() {
                    raw.append(q)
                    if q == "\"" { break }
                    if q == "\\", let next = chars.first, "\"\\$`".contains(next) {
                        raw.append(next)
                        value.append(next)
                        chars.removeFirst()
                        continue
                    }
                    if q == "$" || q == "`" { literal = false }
                    value.append(q)
                }
            case "\\":
                inWord = true
                raw.append(c)
                if let next = chars.popFirst() {
                    raw.append(next)
                    value.append(next)
                }
            default:
                inWord = true
                if "$`*?[~".contains(c) { literal = false }
                raw.append(c)
                value.append(c)
            }
        }
        finish()
        return words
    }
}
