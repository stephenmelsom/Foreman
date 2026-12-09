import ForemanStore
import Foundation

/// The subagent types Foreman knows a session can start, so a `SubagentPolicy.only` list can deny the others.
///
/// Claude's permission rules can deny one type (`Agent(<type>)`) but not "every type but these" (allow rules do
/// nothing under `--dangerously-skip-permissions`). So the types listed here that the policy doesn't allow are denied
/// (enforced); any other type, e.g. one from a plugin, is only advised against.
public enum AgentCatalog {
    /// Claude Code's own subagent types (as of claude 2.1).
    public static let builtIn = [
        "general-purpose", "Explore", "Plan", "statusline-setup", "claude-code-guide", "claude", "web-fetch",
    ]

    /// The names of the agent files in `<home>/.claude/agents` and `<repoPath>/.claude/agents` (if given), subfolders
    /// included: each `.md` file's frontmatter `name:`, or its file name without the extension. Sorted, no repeats.
    public static func discover(
        repoPath: String?, home: String = NSHomeDirectory(), fileManager: FileManager = .default
    ) -> [String] {
        var names = Set<String>()
        for root in [home, repoPath].compactMap(\.self) {
            let folder = URL(fileURLWithPath: root).appendingPathComponent(".claude/agents")
            guard let files = fileManager.enumerator(at: folder, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files where file.pathExtension == "md" {
                let contents = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                if let name = agentName(contents) ?? ClaudeModel.normalise(file.deletingPathExtension().lastPathComponent) {
                    names.insert(name)
                }
            }
        }
        return names.sorted()
    }

    /// Every type Foreman knows for `project`: the built-in ones, the project's custom agents, then `discovered`
    /// (from `discover`). In that order, without repeats (ignoring case).
    public static func knownTypes(project: Project?, discovered: [String]) -> [String] {
        var seen = Set<String>()
        return (builtIn + CustomAgents.names(project?.customAgents ?? "") + discovered).filter {
            seen.insert($0.lowercased()).inserted
        }
    }

    /// The known types `policy` doesn't allow, for `--disallowedTools Agent(<type>)`. Empty unless it is `.only` with
    /// some types (`deniesAll` denies the whole tool instead).
    public static func deniedTypes(_ policy: SubagentPolicy, known: [String]) -> [String] {
        guard policy.mode == .only, !policy.types.isEmpty else { return [] }
        let allowed = Set(policy.types.map { $0.lowercased() })
        return known.filter { !allowed.contains($0.lowercased()) }
    }

    /// The `name:` in an agent file's YAML frontmatter (quotes removed), if it has one.
    static func agentName(_ contents: String) -> String? {
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard lines.first == "---" else { return nil }
        for line in lines.dropFirst() {
            if line == "---" { break }
            guard line.hasPrefix("name:") else { continue }
            var value = line.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            return ClaudeModel.normalise(value)
        }
        return nil
    }
}
