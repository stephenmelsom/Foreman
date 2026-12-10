import Foundation

/// What a session's Claude is doing, read from the end of its transcripts.
public enum SessionActivity: Sendable, Hashable {
    /// In a turn: a prompt or tool result waits for a response, a response asked for tools, or a subagent is still at
    /// work.
    case working
    /// Its last turn ended: it waits at the prompt.
    case idle
    /// No transcript to tell.
    case unknown
}

extension TranscriptUsageReader {
    /// How recently a subagent's transcript must have changed for an unfinished one to count as at work. One the user
    /// interrupted never finishes.
    static let subagentWindow: TimeInterval = 10 * 60
    /// How much of a transcript's end is read before falling back to all of it.
    static let tailBytes = 512 * 1024

    /// Whether the session is in a turn. A `/clear` continues it in a new transcript that names this one
    /// (`derived-from`), so that one is read instead.
    public func activity(sessionId: String, now: Date = Date()) -> SessionActivity {
        guard UUID(uuidString: sessionId) != nil else { return .unknown }
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        guard let first = directories.first(where: { Self.exists($0.appending(path: "\(sessionId).jsonl")) }) else {
            return .unknown
        }
        var id = sessionId
        var seen: Set<String> = [id]
        while let next = Self.clearedInto(id, in: first), seen.insert(next).inserted { id = next }

        let main = first.appending(path: "\(id).jsonl")
        let state = Self.turnState(main, includeSidechains: false) ?? .idle
        if state != .idle { return state }
        for file in files(sessionId: id, in: [first]) where file != main {
            guard let modified = Self.modified(file), now.timeIntervalSince(modified) < Self.subagentWindow else {
                continue
            }
            if Self.turnState(file, includeSidechains: true) == .working { return .working }
        }
        return .idle
    }

    /// The transcript `/clear` started from session `id`, in the same directory, if any.
    private static func clearedInto(_ id: String, in directory: URL) -> String? {
        let main = directory.appending(path: "\(id).jsonl")
        let since = modified(main) ?? .distantPast
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var found: (id: String, date: Date)?
        for name in names where name.hasSuffix(".jsonl") {
            let candidate = String(name.dropLast(".jsonl".count))
            let url = directory.appending(path: name)
            guard candidate != id, UUID(uuidString: candidate) != nil, let date = modified(url), date >= since,
                date > found?.date ?? .distantPast, derives(url, from: id)
            else { continue }
            found = (candidate, date)
        }
        return found?.id
    }

    /// Whether the transcript's opening records say it was cleared from session `id`.
    private static func derives(_ url: URL, from id: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16 * 1024) else { return false }
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                record["type"] as? String == "derived-from"
            else { continue }
            let sessions = record["sessions"] as? [[String: Any]] ?? []
            return sessions.contains { $0["id"] as? String == id && $0["via"] as? String == "clear" }
        }
        return false
    }

    /// The state the file's last conversation record leaves the session in: its end first, then all of it. Nil if no
    /// record says.
    static func turnState(_ url: URL, includeSidechains: Bool) -> SessionActivity? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let tail = try? handle.readToEnd() else { return nil }
        if let state = turnState(tail, partialFirstLine: start > 0, includeSidechains: includeSidechains) {
            return state
        }
        guard start > 0, (try? handle.seek(toOffset: 0)) != nil, let all = try? handle.readToEnd() else { return nil }
        return turnState(all, partialFirstLine: false, includeSidechains: includeSidechains)
    }

    static func turnState(_ data: Data, partialFirstLine: Bool, includeSidechains: Bool) -> SessionActivity? {
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if partialFirstLine, !lines.isEmpty { lines.removeFirst() }
        for line in lines.reversed() {
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                includeSidechains || record["isSidechain"] as? Bool != true,
                let state = turnState(of: record)
            else { continue }
            return state
        }
        return nil
    }

    /// What one record says, or nil if it says nothing (not part of the conversation, or a local command such as
    /// `/model` that starts no turn).
    static func turnState(of record: [String: Any]) -> SessionActivity? {
        let message = record["message"] as? [String: Any] ?? [:]
        switch record["type"] as? String {
        case "assistant":
            switch message["stop_reason"] as? String {
            case nil, "tool_use", "pause_turn": return .working
            default: return .idle
            }
        case "user":
            let text = text(of: message["content"])
            if text.hasPrefix("[Request interrupted by user") { return .idle }
            if text.hasPrefix("<local-command-") || text.hasPrefix("<command-name>") { return nil }
            return .working
        default:
            return nil
        }
    }

    /// A message's text: the string, or its first block's text (a tool result has none).
    private static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        let first = (content as? [[String: Any]])?.first
        return first?["text"] as? String ?? ""
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}
