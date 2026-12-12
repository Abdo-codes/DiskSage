import ComposableArchitecture
import Foundation
import Testing
@testable import DiskSage

@MainActor
struct ScheduledEstimateTests {
    @Test(arguments: [true, false])
    func overlappingEstimatesExpireWithoutClearingSiblings(success: Bool) {
        let target = FeatureTestSupport.candidate("build/output")
        let affected = ["build", "build/output", "build/output/tmp", "Build/Output/Cache"]
            .map { FeatureTestSupport.candidate($0) }
        let siblings = ["build/outputs", "build/keep"].map { FeatureTestSupport.candidate($0) }
        var state = AppFeature.State()
        state.candidates = affected + siblings
        state.selection = Set(state.candidates.map(\.id))
        state.lastScanDate = FeatureTestSupport.epoch
        state.recommendationSummary = "Old selection"
        let report = CleanupReport(items: [
            CleanupItemResult(candidate: target, removedBytes: 100, errorDescription: success ? nil : "Partial cleanup")
        ], freeSpaceBefore: 0, freeSpaceAfter: 100)
        state.invalidateScheduledEstimates(report)
        #expect(state.candidates == siblings)
        #expect(state.selection == Set(siblings.map(\.id)))
        #expect(state.scanAffectedBySchedule)
        #expect(state.recommendationSummary.isEmpty)
        #expect(state.lastScanDate == FeatureTestSupport.epoch)
        #expect(state.pendingDeletionRequest == nil)
    }

    @Test func unrelatedScheduledCleanupLeavesEstimatesAlone() {
        var state = AppFeature.State()
        state.candidates = [FeatureTestSupport.candidate("cache-backup")]
        let before = state
        let item = CleanupItemResult(candidate: FeatureTestSupport.candidate("cache"), removedBytes: 100, errorDescription: nil)
        state.invalidateScheduledEstimates(CleanupReport(items: [item], freeSpaceBefore: 0, freeSpaceAfter: 100))
        #expect(state == before)
    }

    @Test func refreshNoticeSurvivesFailedScanUntilNewResultsArrive() async {
        var state = AppFeature.State()
        state.lastScanDate = FeatureTestSupport.epoch
        state.scanAffectedBySchedule = true
        let store = FeatureTestSupport.store(state) {
            $0.diskSage.scan = { throw FeatureFailure(message: "Unavailable") }
        }
        store.exhaustivity = .off
        await store.send(.scanRequested(.review))
        await store.receive(\.scanFailed)
        #expect(store.state.scanAffectedBySchedule)
        store.dependencies.diskSage.scan = { ScanReport(candidates: []) }
        await store.send(.scanRequested(.review))
        await store.receive(\.scanFinished)
        #expect(!store.state.scanAffectedBySchedule)
    }
}
