import Foundation

/// What one run used, read from its session's Claude Code transcript (`TranscriptUsageReader`). A resumed session's
/// transcript is shared by several runs; each holds only what happened from its start to the next one's.
public struct RunUsage: Codable, Sendable, Hashable {
    /// Input tokens not served from or written to the cache.
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    /// Estimated cost at API list prices of the responses whose model has a known price.
    public var costUSD: Double
    /// Responses whose model has no known price, so `costUSD` leaves them out.
    public var unpricedResponses: Int
    /// Model responses counted. 0: the transcript has nothing from this run yet.
    public var responses: Int
    public var models: [String]
    /// Wall-clock seconds from the run's first transcript record to its last, waiting included.
    public var duration: TimeInterval
    /// Transcript lines that couldn't be read, so the numbers may be low.
    public var unreadableLines: Int
    /// Identifies the transcript files (and time window) this was computed from, so unchanged ones aren't re-read.
    public var source: String

    public init(
        inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0,
        costUSD: Double = 0, unpricedResponses: Int = 0, responses: Int = 0, models: [String] = [],
        duration: TimeInterval = 0, unreadableLines: Int = 0, source: String = ""
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.costUSD = costUSD
        self.unpricedResponses = unpricedResponses
        self.responses = responses
        self.models = models
        self.duration = duration
        self.unreadableLines = unreadableLines
        self.source = source
    }

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case cacheWriteTokens = "cache_write_tokens"
        case costUSD = "cost_usd"
        case unpricedResponses = "unpriced_responses"
        case responses, models, duration, source
        case unreadableLines = "unreadable_lines"
    }
}

/// The sum over some runs (a feature's, a project's, or just one).
public struct RunTotals: Sendable, Hashable {
    /// Nil: no run's duration is known.
    public private(set) var duration: TimeInterval?
    /// Every input token, cached or not.
    public private(set) var tokensIn = 0
    public private(set) var tokensOut = 0
    public private(set) var cacheReadTokens = 0
    public private(set) var cacheWriteTokens = 0
    public private(set) var costUSD = 0.0
    public private(set) var responses = 0
    public private(set) var unpricedResponses = 0
    public private(set) var unreadableLines = 0
    public private(set) var models: [String] = []
    public private(set) var runs = 0
    /// Runs with token numbers.
    public private(set) var runsWithUsage = 0

    public var hasTokens: Bool { responses > 0 }
    /// Some numbers are missing: a run without a transcript, or unreadable lines in one.
    public var isPartial: Bool { runsWithUsage < runs || unreadableLines > 0 }

    public init(runs list: [Run]) {
        var models: Set<String> = []
        for run in list {
            runs += 1
            if let seconds = run.duration { duration = (duration ?? 0) + seconds }
            guard let usage = run.usage else { continue }
            unreadableLines += usage.unreadableLines
            guard usage.responses > 0 else { continue }
            runsWithUsage += 1
            tokensIn += usage.inputTokens + usage.cacheReadTokens + usage.cacheWriteTokens
            tokensOut += usage.outputTokens
            cacheReadTokens += usage.cacheReadTokens
            cacheWriteTokens += usage.cacheWriteTokens
            costUSD += usage.costUSD
            responses += usage.responses
            unpricedResponses += usage.unpricedResponses
            models.formUnion(usage.models)
        }
        self.models = models.sorted()
    }

    /// "1h 5m · 1.2M in · 34k out · ~$2.10". Nil when nothing is known.
    public var summary: String? {
        var parts: [String] = []
        if let duration { parts.append(UsageFormat.duration(duration)) }
        if hasTokens {
            parts.append("\(UsageFormat.tokens(tokensIn)) in")
            parts.append("\(UsageFormat.tokens(tokensOut)) out")
            if let cost { parts.append(cost) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "~$2.10"; "≥ $2.10" when some responses have no known price; nil when none has one.
    public var cost: String? {
        guard hasTokens, unpricedResponses < responses else { return nil }
        return (unpricedResponses > 0 ? "≥ " : "~") + UsageFormat.cost(costUSD)
    }

    /// The breakdown behind `summary`, for a tooltip.
    public var detail: String {
        var lines: [String] = []
        if hasTokens {
            lines.append(
                "Input includes \(UsageFormat.tokens(cacheReadTokens)) read from and "
                    + "\(UsageFormat.tokens(cacheWriteTokens)) written to the cache.")
            lines.append("Models: \(models.joined(separator: ", "))")
            lines.append("Cost is an estimate at API list prices, not what a subscription is charged.")
        }
        if unpricedResponses > 0 { lines.append("Some models have no known price and aren't in the cost.") }
        if isPartial { lines.append("Partial: some transcripts are missing or couldn't be fully read.") }
        return lines.joined(separator: "\n")
    }
}

public enum UsageFormat {
    public static func tokens(_ count: Int) -> String {
        let value = Double(count)
        if count < 1_000 { return "\(count)" }
        if value < 999_950 { return trimmed(value / 1_000) + "k" }
        return trimmed(value / 1_000_000) + "M"
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }

    public static func cost(_ usd: Double) -> String {
        if usd > 0, usd < 0.01 { return "<$0.01" }
        return "$" + String(format: "%.2f", usd)
    }

    /// One decimal, dropped when it is zero.
    private static func trimmed(_ value: Double) -> String {
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}
