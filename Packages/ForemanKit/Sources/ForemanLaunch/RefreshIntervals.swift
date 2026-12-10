import Foundation

/// One of `ExecutionCoordinator.runBackgroundRefresh`'s polling loops.
public enum RefreshLoop: String, Sendable, Hashable, CaseIterable {
    /// `refreshLiveness`: which sessions are live, and starting queued features.
    case liveness
    /// `refreshPRStates`: the PRs of features in review (and in progress) through `gh`.
    case prs
    /// `refreshPendingMerges`: PRs merged from the app that GitHub hasn't reported merged yet.
    case merges
    /// `refreshUsage`: tokens, cost and duration from the transcripts.
    case usage
}

/// How long each background loop waits between two runs. The app reads them from Settings ▸ Polling.
public struct RefreshIntervals: Sendable, Hashable {
    public var liveness: Duration
    public var prs: Duration
    public var merges: Duration
    public var usage: Duration

    public init(liveness: Duration, prs: Duration, merges: Duration, usage: Duration) {
        self.liveness = liveness
        self.prs = prs
        self.merges = merges
        self.usage = usage
    }

    public static let defaults = RefreshIntervals(
        liveness: .seconds(3), prs: .seconds(300), merges: .seconds(20), usage: .seconds(15))

    /// The shortest and longest interval each loop accepts. Below the minimum, `gh` and the launcher would be asked
    /// far more often than anything changes; above the maximum, a finished session or a merged PR goes unnoticed too
    /// long.
    public static func range(_ loop: RefreshLoop) -> ClosedRange<Duration> {
        switch loop {
        case .liveness: .seconds(1)...(.seconds(60))
        case .prs: .seconds(60)...(.seconds(3600))
        case .merges: .seconds(5)...(.seconds(300))
        case .usage: .seconds(5)...(.seconds(600))
        }
    }

    public subscript(loop: RefreshLoop) -> Duration {
        get {
            switch loop {
            case .liveness: liveness
            case .prs: prs
            case .merges: merges
            case .usage: usage
            }
        }
        set {
            switch loop {
            case .liveness: liveness = newValue
            case .prs: prs = newValue
            case .merges: merges = newValue
            case .usage: usage = newValue
            }
        }
    }

    /// Every interval moved into its `range`.
    public func clamped() -> RefreshIntervals {
        var result = self
        for loop in RefreshLoop.allCases {
            let range = Self.range(loop)
            result[loop] = min(max(self[loop], range.lowerBound), range.upperBound)
        }
        return result
    }
}
