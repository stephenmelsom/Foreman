import ForemanStore
import Foundation

/// One session's Claude Code transcript (JSONL, one record per line), reduced to what usage needs.
///
/// An `assistant` record holds one content block of a response; every block's record repeats the response's
/// `message.id` and `usage`, so responses are counted once, by id. Everything is optional: records and fields this
/// doesn't understand are skipped.
struct Transcript {
    /// One request to a model.
    struct Response {
        var date: Date
        var model: String
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite5m = 0
        var cacheWrite1h = 0
        var webSearches = 0
        var fast = false
        var usOnly = false

        /// Estimated US dollars, or nil if the model has no known price.
        var cost: Double? {
            let prompt = input + cacheRead + cacheWrite5m + cacheWrite1h
            guard let price = ModelPricing.of(model: model, promptTokens: prompt) else { return nil }
            var tokens = Double(input) * price.input
            tokens += Double(output) * price.output
            tokens += Double(cacheRead) * price.cacheRead
            tokens += Double(cacheWrite5m) * price.cacheWrite5m
            tokens += Double(cacheWrite1h) * price.cacheWrite1h
            var multiplier = 1.0
            if fast, price.hasFast { multiplier *= 2 }
            if usOnly { multiplier *= 1.1 }
            return tokens / 1_000_000 * multiplier + Double(webSearches) * ModelPricing.webSearch
        }
    }

    private(set) var responses: [String: Response] = [:]
    /// The time of every record that has one.
    private(set) var dates: [Date] = []
    private(set) var unreadableLines = 0

    /// Adds one file's records. A last line without a newline that doesn't parse is still being written, not damaged.
    mutating func add(_ data: Data) {
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() where !line.isEmpty {
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                if index < lines.count - 1 { unreadableLines += 1 }
                continue
            }
            add(record)
        }
    }

    private mutating func add(_ record: [String: Any]) {
        guard let text = record["timestamp"] as? String,
            let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        else { return }
        dates.append(date)
        guard record["type"] as? String == "assistant", let message = record["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any], let model = message["model"] as? String,
            // Claude Code's own placeholder messages (an API error, an interrupt): no request was made.
            model != "<synthetic>"
        else { return }
        let id = message["id"] as? String ?? record["uuid"] as? String ?? text
        keep(Self.response(usage, model: model, date: date), id: id)

        // Calls the top-level numbers leave out (an advisor, a server-side compaction).
        for (index, step) in (usage["iterations"] as? [[String: Any]] ?? []).enumerated() {
            guard let type = step["type"] as? String, type == "advisor_message" || type == "compaction" else { continue }
            keep(Self.response(step, model: step["model"] as? String ?? model, date: date), id: "\(id)/\(index)")
        }
    }

    /// Records of one response can differ while it streams: the one with the most output is the final one.
    private mutating func keep(_ response: Response, id: String) {
        guard let seen = responses[id] else {
            responses[id] = response
            return
        }
        var latest = response.output >= seen.output ? response : seen
        latest.date = min(seen.date, response.date)
        responses[id] = latest
    }

    private static func response(_ usage: [String: Any], model: String, date: Date) -> Response {
        func count(_ key: String, in dictionary: [String: Any]) -> Int { dictionary[key] as? Int ?? 0 }
        var response = Response(date: date, model: model)
        response.input = count("input_tokens", in: usage)
        response.output = count("output_tokens", in: usage)
        response.cacheRead = count("cache_read_input_tokens", in: usage)
        // The split by lifetime prices the writes; without it they count as 5-minute ones.
        let split = usage["cache_creation"] as? [String: Any] ?? [:]
        response.cacheWrite1h = count("ephemeral_1h_input_tokens", in: split)
        response.cacheWrite5m = max(
            count("cache_creation_input_tokens", in: usage) - response.cacheWrite1h,
            count("ephemeral_5m_input_tokens", in: split))
        response.webSearches = count("web_search_requests", in: usage["server_tool_use"] as? [String: Any] ?? [:])
        response.fast = usage["speed"] as? String == "fast"
        response.usOnly = usage["inference_geo"] as? String == "us"
        return response
    }

    /// What happened in `window`. A response belongs to the window it started in.
    func usage(in window: Range<Date>, source: String) -> RunUsage {
        var usage = RunUsage(unreadableLines: unreadableLines, source: source)
        var models: Set<String> = []
        for response in responses.values where window.contains(response.date) {
            usage.responses += 1
            usage.inputTokens += response.input
            usage.outputTokens += response.output
            usage.cacheReadTokens += response.cacheRead
            usage.cacheWriteTokens += response.cacheWrite5m + response.cacheWrite1h
            if let cost = response.cost { usage.costUSD += cost } else { usage.unpricedResponses += 1 }
            models.insert(response.model)
        }
        usage.models = models.sorted()
        let inside = dates.filter(window.contains)
        if let first = inside.min(), let last = inside.max() { usage.duration = last.timeIntervalSince(first) }
        return usage
    }
}

/// Finds sessions' transcripts under Claude Code's config directory and works out what each run used.
///
/// A session is `projects/<directory>/<session id>.jsonl`, with its subagents' transcripts under
/// `projects/<directory>/<session id>/subagents/`. Every project directory is searched, so Foreman needn't know how
/// Claude Code names them (a worktree session's isn't the repo's).
public struct TranscriptUsageReader: Sendable {
    public let projectsDirectory: URL

    public init(projectsDirectory: URL) {
        self.projectsDirectory = projectsDirectory
    }

    /// `$CLAUDE_CONFIG_DIR/projects`, or `~/.claude/projects`.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        let config = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude")
        return Self(projectsDirectory: config.appending(path: "projects"))
    }

    /// The new usage of each run (by run id) whose transcript changed since it was stored. A run whose transcript is
    /// gone keeps what it had. `runs` must hold every run of each session in it.
    public func updates(for runs: [Run]) -> [Int64: RunUsage] {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        var updates: [Int64: RunUsage] = [:]
        for (sessionId, unsorted) in Dictionary(grouping: runs, by: \.sessionId) {
            // Only a real id may become part of a path.
            guard UUID(uuidString: sessionId) != nil else { continue }
            let files = files(sessionId: sessionId, in: directories)
            if files.isEmpty { continue }
            let session = unsorted.sorted { ($0.startedAt, $0.id ?? 0) < ($1.startedAt, $1.id ?? 0) }
            let fingerprint = Self.fingerprint(files)
            var transcript: Transcript?
            for (index, run) in session.enumerated() {
                let from = index == 0 ? Date.distantPast : run.startedAt
                let to = index + 1 < session.count ? session[index + 1].startedAt : Date.distantFuture
                let source = "\(fingerprint)/\(from.timeIntervalSince1970)-\(to.timeIntervalSince1970)"
                guard let id = run.id, run.usage?.source != source else { continue }
                if transcript == nil {
                    var read = Transcript()
                    for file in files {
                        if let data = try? Data(contentsOf: file) { read.add(data) }
                    }
                    transcript = read
                }
                updates[id] = transcript?.usage(in: from..<max(from, to), source: source)
            }
        }
        return updates
    }

    private func files(sessionId: String, in directories: [URL]) -> [URL] {
        var files: [URL] = []
        for directory in directories {
            let main = directory.appending(path: "\(sessionId).jsonl")
            if FileManager.default.fileExists(atPath: main.path) { files.append(main) }
            let subagents = directory.appending(path: "\(sessionId)/subagents")
            let nested = FileManager.default.enumerator(at: subagents, includingPropertiesForKeys: nil)
            while let file = nested?.nextObject() as? URL {
                if file.pathExtension == "jsonl" { files.append(file) }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Changes whenever a file is added, appended to or rewritten.
    private static func fingerprint(_ files: [URL]) -> String {
        var size = 0
        var newest = 0.0
        for file in files {
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            size += attributes?[.size] as? Int ?? 0
            newest = max(newest, (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        }
        return "\(files.count):\(size):\(newest)"
    }
}
