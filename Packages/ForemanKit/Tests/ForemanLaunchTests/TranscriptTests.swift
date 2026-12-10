import ForemanStore
import Foundation
import Testing
@testable import ForemanLaunch

private func date(_ text: String) -> Date {
    try! Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

private func fixture() throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "transcript", withExtension: "jsonl", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

/// One `assistant` record with a single response.
private func response(id: String, at time: String, model: String = "claude-sonnet-5-5", output: Int) -> String {
    """
    {"type":"assistant","timestamp":"\(time)","message":{"id":"\(id)","model":"\(model)","usage":\
    {"input_tokens":10,"output_tokens":\(output)}}}

    """
}

/// A temp `projects` directory.
private final class Projects {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("foreman-transcripts-\(UUID().uuidString)")
    var reader: TranscriptUsageReader { TranscriptUsageReader(projectsDirectory: root) }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}

private let session = "11111111-2222-3333-4444-555555555555"

private func run(id: Int64, started: String, usage: RunUsage? = nil, session id2: String = session) -> Run {
    Run(id: id, featureId: 1, sessionId: id2, workingDirectory: "/tmp", startedAt: date(started), usage: usage)
}

@Suite struct TranscriptTests {
    @Test func fixtureCountsEachResponseOnce() throws {
        var transcript = Transcript()
        transcript.add(try fixture())
        let usage = transcript.usage(in: .distantPast ..< .distantFuture, source: "s")

        // msg_1 (two records), msg_2 and its advisor call; the synthetic error isn't a request.
        #expect(usage.responses == 3)
        #expect(usage.inputTokens == 1_600)
        #expect(usage.outputTokens == 310)
        #expect(usage.cacheReadTokens == 10_000)
        #expect(usage.cacheWriteTokens == 2_400)
        #expect(usage.models == ["claude-opus-5-5", "claude-sonnet-5-5"])
        // msg_1: $0.024 (1h cache write); msg_2: $0.004 (5m); advisor: $0.0006.
        #expect(abs(usage.costUSD - 0.0286) < 1e-9)
        #expect(usage.unpricedResponses == 0)
        #expect(usage.duration == 300)
        #expect(usage.unreadableLines == 1)
    }

    @Test func aLineStillBeingWrittenIsNotCountedAsDamage() {
        var transcript = Transcript()
        let text = response(id: "m", at: "2026-12-09T10:00:00.000Z", output: 1) + #"{"type":"assist"#
        transcript.add(Data(text.utf8))
        #expect(transcript.unreadableLines == 0)
        #expect(transcript.responses.count == 1)
    }

    @Test func unknownModelsAreCountedButNotPriced() {
        var transcript = Transcript()
        transcript.add(Data(response(id: "m", at: "2026-12-09T10:00:00.000Z", model: "claude-next-9", output: 7).utf8))
        let usage = transcript.usage(in: .distantPast ..< .distantFuture, source: "")
        #expect(usage.outputTokens == 7)
        #expect(usage.costUSD == 0)
        #expect(usage.unpricedResponses == 1)
        let totals = RunTotals(runs: [run(id: 1, started: "2026-12-09T10:00:00.000Z", usage: usage)])
        #expect(totals.cost == nil)
        #expect(totals.summary == "0s · 10 in · 7 out")
    }

    @Test func pricingHandlesSuffixesFastModeAndLongPrompts() {
        #expect(ModelPricing.of(model: "claude-haiku-4-5-20251001", promptTokens: 0)?.input == 1)
        #expect(ModelPricing.of(model: "claude-opus-5-5[1m]", promptTokens: 0)?.output == 20)
        #expect(ModelPricing.of(model: "claude-haiku-5-5", promptTokens: 100_000)?.input == 0.1)
        #expect(ModelPricing.of(model: "claude-haiku-5-5", promptTokens: 100_001)?.input == 0.5)
        let fast = Transcript.Response(date: .now, model: "claude-opus-5-5", input: 1_000_000, fast: true)
        #expect(fast.cost == 8)
    }

    @Test func readerAddsSubagentTranscripts() throws {
        let projects = try Projects()
        try projects.write(String(decoding: fixture(), as: UTF8.self), "-repo--claude-worktrees-x/\(session).jsonl")
        // A forked subagent repeats the parent's msg_1; msg_sub is its own.
        let sub = response(id: "msg_1", at: "2026-12-09T10:00:02.000Z", model: "claude-opus-5-5", output: 100)
            + response(id: "msg_sub", at: "2026-12-09T10:03:00.000Z", output: 40)
        try projects.write(sub, "-repo--claude-worktrees-x/\(session)/subagents/agent-a1.jsonl")

        let updates = projects.reader.updates(for: [run(id: 1, started: "2026-12-09T09:59:00.000Z")])
        let usage = try #require(updates[1])
        #expect(usage.responses == 4)
        #expect(usage.outputTokens == 350)
    }

    @Test func resumedRunsSplitTheSharedTranscript() throws {
        let projects = try Projects()
        try projects.write(
            response(id: "a", at: "2026-12-09T10:00:00.000Z", output: 1)
                + response(id: "b", at: "2026-12-09T10:10:00.000Z", output: 2)
                + response(id: "c", at: "2026-12-09T11:00:00.000Z", output: 4),
            "-repo/\(session).jsonl")
        let runs = [run(id: 1, started: "2026-12-09T09:59:00.000Z"), run(id: 2, started: "2026-12-09T10:30:00.000Z")]

        let updates = projects.reader.updates(for: runs)
        #expect(updates[1]?.outputTokens == 3)
        #expect(updates[1]?.duration == 600)
        #expect(updates[2]?.outputTokens == 4)
        #expect(RunTotals(runs: runs.map { run(id: $0.id!, started: "2026-12-09T10:00:00.000Z", usage: updates[$0.id!]) })
            .tokensOut == 7)
    }

    @Test func unchangedTranscriptsAreNotReportedAgainAndMissingOnesChangeNothing() throws {
        let projects = try Projects()
        let started = "2026-12-09T09:59:00.000Z"
        #expect(projects.reader.updates(for: [run(id: 1, started: started)]).isEmpty)
        // Not a session id: never turned into a path.
        #expect(projects.reader.updates(for: [run(id: 1, started: started, session: "../x")]).isEmpty)

        let path = "-repo/\(session).jsonl"
        let first = response(id: "a", at: "2026-12-09T10:00:00.000Z", output: 1)
        try projects.write(first, path)
        let usage = try #require(projects.reader.updates(for: [run(id: 1, started: started)])[1])
        #expect(projects.reader.updates(for: [run(id: 1, started: started, usage: usage)]).isEmpty)

        try projects.write(first + response(id: "b", at: "2026-12-09T10:01:00.000Z", output: 2), path)
        #expect(projects.reader.updates(for: [run(id: 1, started: started, usage: usage)])[1]?.outputTokens == 3)

        try FileManager.default.removeItem(at: projects.root)
        #expect(projects.reader.updates(for: [run(id: 1, started: started, usage: usage)]).isEmpty)
    }

    @MainActor @Test func coordinatorStoresUsageOnTheRun() async throws {
        let projects = try Projects()
        let temp = try TempStore()
        let project = try temp.store.addProject(Project(name: "p", repoPath: temp.dir.path))
        let feature = try temp.store.createFeature(projectId: project.id!, title: "f")
        let added = try temp.store.addRun(
            Run(featureId: feature.id!, sessionId: session, workingDirectory: temp.dir.path,
                startedAt: date("2026-12-09T09:59:00.000Z")))
        try projects.write(String(decoding: fixture(), as: UTF8.self), "-repo/\(session).jsonl")
        let coordinator = ExecutionCoordinator(store: temp.store, launcher: FakeLauncher(), prChecker: FakePRChecker())

        await coordinator.refreshUsage()
        #expect(try temp.store.runs(featureId: feature.id!).first?.usage == nil, "no reader, nothing read")

        coordinator.usageReader = projects.reader
        await coordinator.refreshUsage()
        let stored = try #require(temp.store.runs(featureId: feature.id!).first)
        #expect(stored.id == added.id)
        #expect(stored.usage?.outputTokens == 310)
        #expect(stored.duration == 300)
        #expect(coordinator.lastError == nil)
    }
}

@Suite struct RunTotalsTests {
    @Test func sumsRunsAndMarksMissingOnes() {
        let start = Date(timeIntervalSince1970: 0)
        let measured = Run(
            featureId: 1, sessionId: "a", workingDirectory: "/", startedAt: start,
            usage: RunUsage(
                inputTokens: 200_000, outputTokens: 34_000, cacheReadTokens: 1_000_000, costUSD: 2.1, responses: 3,
                duration: 3_600))
        let bare = Run(
            featureId: 1, sessionId: "b", workingDirectory: "/", startedAt: start,
            endedAt: start.addingTimeInterval(300))
        let totals = RunTotals(runs: [measured, bare])
        #expect(totals.summary == "1h 5m · 1.2M in · 34k out · ~$2.10")
        #expect(totals.isPartial)
        #expect(RunTotals(runs: [Run(featureId: 1, sessionId: "c", workingDirectory: "/")]).summary == nil)
    }

    @Test func formatting() {
        #expect(UsageFormat.tokens(999) == "999")
        #expect(UsageFormat.tokens(1_000) == "1k")
        #expect(UsageFormat.tokens(999_999) == "1M")
        #expect(UsageFormat.duration(59) == "59s")
        #expect(UsageFormat.duration(61) == "1m 1s")
        #expect(UsageFormat.cost(0.004) == "<$0.01")
    }
}
