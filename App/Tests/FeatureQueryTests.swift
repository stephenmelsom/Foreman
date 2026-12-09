import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

@Suite struct FeatureQueryTests {
    private func feature(_ id: Int64, _ title: String, project: Int64 = 1, status: FeatureStatus = .idea,
        body: String = "", branch: String? = nil) -> Feature
    {
        Feature(id: id, projectId: project, title: title, body: body, status: status, branch: branch)
    }

    @Test func sectionsFollowDisplayOrderAndKeepInputOrder() {
        let features = [
            feature(1, "a", status: .idea), feature(2, "b", status: .done), feature(3, "c", status: .inProgress),
            feature(4, "d", status: .idea), feature(5, "e", status: .review),
        ]
        let sections = FeatureQuery.sections(features)
        #expect(sections.map(\.status) == [.inProgress, .review, .idea, .done])
        #expect(sections.first { $0.status == .idea }?.features.map(\.key) == [1, 4])
        #expect(sections.map(\.features.count).reduce(0, +) == features.count)
        #expect(FeatureQuery.sections([]).isEmpty)
    }

    @Test func scopesFilterByStatusLivenessAndProject() {
        let features = [
            feature(1, "a", project: 1, status: .review), feature(2, "b", project: 2, status: .inProgress),
            feature(3, "c", project: 2, status: .review), feature(4, "d", project: 1, status: .ready),
        ]
        func ids(_ scope: SidebarItem) -> [Int64] {
            FeatureQuery.filter(features, scope: scope, search: "", projectNames: [:], isLive: { $0 == 2 }).map(\.key)
        }
        #expect(ids(.allFeatures) == [1, 2, 3, 4])
        #expect(ids(.reviewQueue) == [1, 3])
        #expect(ids(.running) == [2])
        #expect(ids(.project(1)) == [1, 4])
        #expect(ids(.project(99)) == [])
        #expect(SidebarItem.allFeatures.isCrossProject)
        #expect(!SidebarItem.project(1).isCrossProject)
    }

    @Test func searchMatchesEveryTermAcrossFieldsAndIds() {
        let features = [
            feature(1, "Dark mode", project: 1, body: "Use the **system** appearance"),
            feature(2, "DXF import", project: 2, branch: "feat-2-dxf-splines"),
            feature(12, "Arc fitting", project: 2),
        ]
        let names: [Int64: String] = [1: "Website", 2: "Whittle"]
        func ids(_ search: String) -> [Int64] {
            FeatureQuery.filter(features, scope: .allFeatures, search: search, projectNames: names, isLive: { _ in false })
                .map(\.key)
        }
        #expect(ids("") == [1, 2, 12])
        #expect(ids("   ") == [1, 2, 12])
        #expect(ids("DARK") == [1])
        #expect(ids("system") == [1], "matches the spec body")
        #expect(ids("splines") == [2], "matches the branch")
        #expect(ids("whittle") == [2, 12], "matches the project name")
        #expect(ids("whittle arc") == [12], "every term must match")
        #expect(ids("#12") == [12])
        #expect(ids("12") == [12])
        #expect(ids("nothing-here") == [])
    }

    @Test func recentActivityWindowIsFiveMinutes() {
        let now = Date()
        #expect(FeatureQuery.hasRecentActivity(lastNote: now.addingTimeInterval(-60), now: now))
        #expect(FeatureQuery.hasRecentActivity(lastNote: now.addingTimeInterval(-300), now: now))
        #expect(!FeatureQuery.hasRecentActivity(lastNote: now.addingTimeInterval(-301), now: now))
        #expect(!FeatureQuery.hasRecentActivity(lastNote: nil, now: now))
    }

    @Test func markdownBlocksParseHeadingsListsAndParagraphs() {
        let blocks = MarkdownBlock.parse("""
            # Title
            First line
            second line

            - one
            - [ ] todo
            - [x] done
            #hashtag not a heading
            """)
        #expect(blocks.map(\.kind) == [
            .heading(level: 1), .paragraph, .bullet(checked: nil), .bullet(checked: false), .bullet(checked: true),
            .paragraph,
        ])
        #expect(blocks[0].text == "Title")
        #expect(blocks[1].text == "First line\nsecond line")
        #expect(blocks[3].text == "todo")
        #expect(blocks.map(\.id) == Array(0..<6))
    }

    @Test func debugFlagsPickFakesAndDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "foreman-tests-\(UUID().uuidString)"))
        let plain = AppConfiguration.fromProcess(arguments: defaults, environment: [:])
        #expect(!plain.useFakes)
        #expect(plain.backgroundRefresh)
        #expect(!plain.simulateLiveness)

        let fakes = AppConfiguration.fromProcess(arguments: defaults, environment: ["FOREMAN_FAKES": "1"])
        #expect(fakes.useFakes)
        #expect(fakes.backgroundRefresh, "fakes still run the real coordinator, against FakeLauncher")
        #expect(!fakes.simulateLiveness)
        #expect(fakes.makeLauncher() is FakeLauncher)

        defaults.set(false, forKey: "ForemanBackgroundRefresh")
        let override = AppConfiguration.fromProcess(arguments: defaults, environment: ["FOREMAN_FAKES": "yes"])
        #expect(override.useFakes)
        #expect(!override.backgroundRefresh, "an explicit flag wins")
    }

    @Test func liveConfigurationRoutesBetweenTmuxAndGhostty() throws {
        let launcher = try #require(AppConfiguration.live.makeLauncher(databasePath: "/tmp/x.db") as? RoutingLauncher)
        let tmux = try #require(launcher.tmux as? TmuxLauncher)
        #expect(tmux.server?.socketName.hasPrefix("foreman-") == true, "a non-default database gets its own socket")
        #expect(launcher.ghostty is GhosttyLauncher)

        let defaults = try #require(UserDefaults(suiteName: "foreman-tests-\(UUID().uuidString)"))
        #expect(LauncherSettings.kind(defaults) == (LauncherSettings.tmuxExecutable != nil ? .tmux : .ghostty))
        defaults.set("ghostty", forKey: LauncherSettings.kindKey)
        #expect(LauncherSettings.kind(defaults) == .ghostty)
    }
}
