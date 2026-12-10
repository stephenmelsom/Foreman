import ForemanLaunch
import Foundation

/// How often the coordinator's background loops poll, as chosen in Settings ▸ Polling (stored in `UserDefaults` as
/// whole seconds). A missing or zero value means the loop's default; anything else is clamped to its range.
enum RefreshSettings {
    static func key(_ loop: RefreshLoop) -> String {
        switch loop {
        case .liveness: "ForemanRefreshLivenessSeconds"
        case .prs: "ForemanRefreshPRSeconds"
        case .merges: "ForemanRefreshMergesSeconds"
        case .usage: "ForemanRefreshUsageSeconds"
        }
    }

    static func defaultSeconds(_ loop: RefreshLoop) -> Int {
        Int(RefreshIntervals.defaults[loop].components.seconds)
    }

    static func range(_ loop: RefreshLoop) -> ClosedRange<Int> {
        let range = RefreshIntervals.range(loop)
        return Int(range.lowerBound.components.seconds)...Int(range.upperBound.components.seconds)
    }

    /// The stored seconds of `loop`, or its default; clamped to its range.
    static func seconds(_ loop: RefreshLoop, _ defaults: UserDefaults = .standard) -> Int {
        seconds(loop, stored: defaults.integer(forKey: key(loop)))
    }

    /// `stored` (0: unset) as the seconds `loop` polls at.
    static func seconds(_ loop: RefreshLoop, stored: Int) -> Int {
        stored == 0 ? defaultSeconds(loop) : clamp(stored, loop)
    }

    static func clamp(_ seconds: Int, _ loop: RefreshLoop) -> Int {
        let range = range(loop)
        return min(max(seconds, range.lowerBound), range.upperBound)
    }

    static func intervals(_ defaults: UserDefaults = .standard) -> RefreshIntervals {
        var intervals = RefreshIntervals.defaults
        for loop in RefreshLoop.allCases { intervals[loop] = .seconds(seconds(loop, defaults)) }
        return intervals
    }

    /// Forgets every stored interval, so each loop polls at its default again.
    static func restoreDefaults(_ defaults: UserDefaults = .standard) {
        for loop in RefreshLoop.allCases { defaults.removeObject(forKey: key(loop)) }
    }
}
