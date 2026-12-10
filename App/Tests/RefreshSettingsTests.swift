import ForemanLaunch
import Foundation
import Testing

@testable import Foreman

@Suite struct RefreshSettingsTests {
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "foreman-tests-\(UUID().uuidString)"))
    }

    @Test func unsetIntervalsAreTheDefaults() {
        #expect(RefreshSettings.intervals(defaults) == .defaults)
        #expect(RefreshSettings.intervals(defaults).prs == .seconds(300))
    }

    @Test func storedSecondsAreUsed() {
        defaults.set(120, forKey: RefreshSettings.key(.prs))
        defaults.set(5, forKey: RefreshSettings.key(.liveness))
        defaults.set(30, forKey: RefreshSettings.key(.usage))
        defaults.set(60, forKey: RefreshSettings.key(.merges))
        #expect(
            RefreshSettings.intervals(defaults)
                == RefreshIntervals(liveness: .seconds(5), prs: .seconds(120), merges: .seconds(60), usage: .seconds(30)))
    }

    @Test func outOfRangeValuesAreClamped() {
        defaults.set(10, forKey: RefreshSettings.key(.prs))
        defaults.set(-4, forKey: RefreshSettings.key(.liveness))
        defaults.set(100_000, forKey: RefreshSettings.key(.usage))
        let intervals = RefreshSettings.intervals(defaults)
        #expect(intervals.prs == .seconds(60))
        #expect(intervals.liveness == .seconds(1))
        #expect(intervals.usage == .seconds(600))
        #expect(intervals.merges == RefreshIntervals.defaults.merges)
    }

    @Test func restoreDefaultsForgetsEveryStoredInterval() {
        for loop in RefreshLoop.allCases { defaults.set(77, forKey: RefreshSettings.key(loop)) }
        RefreshSettings.restoreDefaults(defaults)
        #expect(RefreshSettings.intervals(defaults) == .defaults)
        #expect(RefreshLoop.allCases.allSatisfy { defaults.object(forKey: RefreshSettings.key($0)) == nil })
    }

    @Test func rangesAndDefaultsAreInSeconds() {
        #expect(RefreshSettings.range(.prs) == 60...3600)
        #expect(RefreshSettings.defaultSeconds(.liveness) == 3)
    }

    /// Tests read none of the user's settings and run no background refresh, so there is nothing to check now.
    @MainActor @Test func aTestModelPollsAtTheDefaultsAndCannotCheckNow() throws {
        let temp = try TempModel()
        #expect(temp.model.coordinator.refreshIntervals() == .defaults)
        #expect(!temp.model.canCheckPullRequestsNow)
    }
}
