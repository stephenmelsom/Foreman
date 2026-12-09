import ForemanLaunch
import ForemanStore
import Foundation
import Testing
@testable import Foreman

@MainActor
@Suite struct MergeAppTests {
    let github = FakePRMerger()
    let temp: TempModel
    let url = "https://github.com/o/r/pull/7"

    init() throws {
        temp = try TempModel(github: github)
    }

    var model: AppModel { temp.model }

    func reviewFeature() throws -> Int64 {
        let project = try temp.addProject("alpha")
        let id = try temp.store.createFeature(projectId: project, title: "Ship it", status: .inProgress).id!
        try temp.store.updateFeature(id: id, FeatureChange(status: .review, prUrl: url), author: "claude")
        model.reload()
        return id
    }

    @Test func mergeIsOfferedOnlyForReviewFeaturesWithAnOpenPR() throws {
        let id = try reviewFeature()
        #expect(model.canMerge(id))
        model.requestMerge(featureId: id)
        #expect(model.activeSheet == .merge(id))

        model.activeSheet = nil
        try temp.store.updateFeature(id: id, FeatureChange(prState: .closed), author: "foreman")
        model.reload()
        #expect(model.mergeRefusal(id) == "The pull request was closed.")
        model.requestMerge(featureId: id)
        #expect(model.activeSheet == nil)
        #expect(model.errorMessage == "The pull request was closed.")

        let ready = try temp.store.createFeature(projectId: temp.addProject("beta"), title: "Not yet", status: .ready).id!
        model.reload()
        #expect(model.mergeRefusal(ready) == "Only features in Review can be merged.")
    }

    @Test func confirmedMergeMovesToDoneAndNotesIt() async throws {
        let id = try reviewFeature()
        let prep = try await model.prepareMerge(featureId: id)
        #expect(prep.status.headRefOid == FakePRMerger.head)
        #expect(prep.defaultOptions.auto == false)

        try await model.merge(prep, options: MergeOptions(method: .squash))

        #expect(github.requests == [MergeRequest(url: url, method: .squash, headRefOid: FakePRMerger.head)])
        #expect(model.feature(id: id)?.status == .done)
        let notes = try temp.store.notes(featureId: id)
        #expect(notes.contains { $0.author == "user" && $0.body == "Merged via Foreman (squash)" })
        #expect(model.pendingMerge(id) == nil)
    }

    @Test func autoMergeShowsAsPendingUntilCancelled() async throws {
        let id = try reviewFeature()
        github.set(PRMergeStatus(
            url: url, number: 7, title: "Ship it", state: .open, headRefOid: FakePRMerger.head,
            mergeStateStatus: .blocked, checks: PRChecks(pending: 1)))
        let prep = try await model.prepareMerge(featureId: id)
        #expect(prep.defaultOptions.auto)

        try await model.merge(prep, options: prep.defaultOptions)
        #expect(model.pendingMerge(id) == .autoMerge(.squash))
        #expect(model.feature(id: id)?.status == .review)

        try await model.cancelAutoMerge(featureId: id)
        #expect(model.pendingMerge(id) == nil)
        #expect(try temp.store.notes(featureId: id).last?.body == "Auto-merge cancelled via Foreman")
    }

    @Test func aFailedMergeKeepsTheFeatureAndCanSendItBack() async throws {
        let id = try reviewFeature()
        github.setFailure(MergeFailure(ghMessage: "X Pull request o/r#7 is not mergeable: the merge commit cannot be cleanly created."))
        let prep = try await model.prepareMerge(featureId: id)

        do {
            try await model.merge(prep, options: MergeOptions(method: .merge))
            Issue.record("merge should have failed")
        } catch let failure as MergeFailure {
            #expect(failure.reason == .conflicts)
            model.requestSendBack(featureId: id, note: failure.sendBackNote(base: prep.status.baseRefName))
        }
        #expect(model.feature(id: id)?.status == .review)
        #expect(model.activeSheet == .sendBack(id, note: "Rebase onto main and resolve conflicts"))

        model.sendBack(featureId: id, note: "Rebase onto main and resolve conflicts")
        #expect(model.feature(id: id)?.status == .inProgress)
    }

    @Test func projectMergeDefaultsAreSaved() throws {
        let id = try temp.addProject("gamma")
        var project = try #require(model.project(id: id))
        project.mergeMethod = .rebase
        project.mergeDeletesBranch = true
        model.updateProject(project)
        #expect(model.project(id: id)?.mergeMethod == .rebase)
        #expect(model.project(id: id)?.mergeDeletesBranch == true)
    }
}
