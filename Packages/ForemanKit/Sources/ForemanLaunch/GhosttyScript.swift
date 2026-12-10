import Foundation

/// The AppleScript `GhosttyLauncher` sends, as pure functions of their inputs (unit-tested; verified against
/// Ghostty 1.4's `Ghostty.sdef`).
public enum GhosttyScript {
    public static let bundleIdentifier = "com.mitchellh.ghostty"

    /// Where a new tab goes.
    public enum Target: Sendable, Hashable {
        /// A new window; the tab is its selected (only) tab.
        case newWindow
        /// A new tab in the front window, or a new window if Ghostty has none.
        case frontWindow
        /// A new tab in the window with this id, or (if it has closed) in the front window or a new window.
        case window(id: String)
    }

    /// `value` as an AppleScript string literal, quotes included: backslashes and double quotes escaped.
    /// Other characters (newlines, tabs, unicode) are legal inside a literal as they are.
    ///
    /// Escapes per Unicode scalar, not per `Character`: a `"` followed by a combining mark is one `Character` that
    /// isn't equal to `"`, but AppleScript still sees the quote and would end the literal there.
    public static func literal(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            default: out.append(scalar)
            }
        }
        out.append("\"")
        return String(out)
    }

    /// `{"K=V", …}`, sorted by key. (`open` no longer sets surface variables: they would outlive claude in the shell.
    /// The command line sets them through `env` instead.)
    public static func environmentList(_ environment: [String: String]) -> String {
        let items = environment.sorted { $0.key < $1.key }.map { literal("\($0.key)=\($0.value)") }
        return "{" + items.joined(separator: ", ") + "}"
    }

    /// Opens one tab for `spec` and returns `<window id>` + linefeed + `<terminal id>`.
    ///
    /// The command goes in as `initial input` (typed into the user's login shell, followed by a return), not as
    /// `command`, so the shell's PATH applies and the shell stays when claude exits. No `environment variables` are
    /// set on the surface: the `FOREMAN_*` variables are on the command line (`env …`), so they end with claude.
    public static func open(_ spec: LaunchSpec, target: Target) -> String {
        let newWindow = [
            "set w to new window with configuration cfg",
            "set t to selected tab of w",
        ]
        let frontOrNew =
            ["if (count of windows) is 0 then"] + indent(newWindow) + [
                "else",
                "    set w to front window",
                "    set t to new tab in w with configuration cfg",
                "end if",
            ]
        let placement: [String]
        switch target {
        case .newWindow:
            placement = newWindow
        case .frontWindow:
            placement = frontOrNew
        case .window(let id):
            placement =
                [
                    "if exists (first window whose id is \(literal(id))) then",
                    "    set w to first window whose id is \(literal(id))",
                    "    set t to new tab in w with configuration cfg",
                    "else",
                ] + indent(frontOrNew) + ["end if"]
        }
        let body =
            [
                "set cfg to new surface configuration",
                "set initial working directory of cfg to \(literal(spec.workingDirectory))",
                "set initial input of cfg to \(literal(spec.commandLine)) & linefeed",
            ] + placement
            // An empty title leaves the tab to the terminal's own title (tmux sets it for its viewer tab).
            + (spec.tabTitle.isEmpty ? [] : ["set name override of t to \(literal(spec.tabTitle))"])
            + ["return (id of w) & linefeed & (id of focused terminal of t)"]
        return tell(body)
    }

    /// Brings Ghostty to the front.
    public static let activate = tell(["activate"])

    /// Focuses the terminal (its window and tab come to the front) and activates Ghostty.
    /// Fails with -1728 if no terminal has that id.
    public static func focus(terminalId: String) -> String {
        focus(whose: "id", is: terminalId)
    }

    /// Focuses the terminal on `tty` (`/dev/ttys011`), as `focus(terminalId:)`. Fails with -1728 if there is none.
    public static func focus(tty: String) -> String {
        focus(whose: "tty", is: tty)
    }

    private static func focus(whose property: String, is value: String) -> String {
        let terminal = "first terminal whose \(property) is \(literal(value))"
        return tell([
            "if not (exists (\(terminal))) then error \"No Ghostty terminal has \(property) \" & \(literal(value)) & \".\" number -1728",
            "focus (\(terminal))",
            "activate",
        ])
    }

    /// Every terminal id, one per line.
    public static let liveTerminalIds = tell([
        "set ids to id of terminals",
        "set AppleScript's text item delimiters to linefeed",
        "set out to ids as text",
        "set AppleScript's text item delimiters to \"\"",
        "return out",
    ])

    /// `tell application id "com.mitchellh.ghostty"` around `lines`.
    static func tell(_ lines: [String]) -> String {
        (["tell application id \(literal(bundleIdentifier))"] + indent(lines) + ["end tell"]).joined(separator: "\n")
    }

    static func indent(_ lines: [String]) -> [String] { lines.map { "    " + $0 } }

    /// Parses `open`'s result into (window id, terminal id).
    public static func parseOpenResult(_ text: String) throws(LaunchError) -> (windowId: String, terminalId: String) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 2, !lines[0].isEmpty, !lines[1].isEmpty else {
            throw .script(message: "Unexpected reply from Ghostty: \(text)", code: 0)
        }
        return (lines[0], lines[1])
    }

    /// Parses `liveTerminalIds`'s result.
    public static func parseIds(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
}
