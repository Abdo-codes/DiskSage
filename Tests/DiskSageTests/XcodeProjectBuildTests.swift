import ComposableArchitecture
import Foundation
import Testing
@testable import DiskSage

struct XcodeProjectBuildTests {
    let hash = "fsimadikzvgqalcrcjftffgsluzr"

    @Test func projectFolderNamesHaveA28LetterHash() {
        #expect(TemporaryBuildOutput.isXcodeProjectFolderName("KidColor-\(hash)"))
        #expect(TemporaryBuildOutput.isXcodeProjectFolderName("associate-app-native-wt-hig4-\(hash)"))
        #expect(!TemporaryBuildOutput.isXcodeProjectFolderName("ModuleCache.noindex"))
        #expect(!TemporaryBuildOutput.isXcodeProjectFolderName("wt-reflex"))
        #expect(!TemporaryBuildOutput.isXcodeProjectFolderName("-\(hash)"))
        #expect(!TemporaryBuildOutput.isXcodeProjectFolderName("App-\(hash.uppercased())"))
    }

    @Test func idleProjectFolderIsOfferedWholeAndSharedCachesAreNot() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let root = "Library/Developer/Xcode/DerivedData"
        try f.write("\(root)/App-\(hash)/info.plist")
        try f.write("\(root)/App-\(hash)/Build/Intermediates.noindex/a.o")
        try f.write("\(root)/ModuleCache.noindex/x.pcm")
        try f.write("\(root)/NoPlist-\(hash)/Build/a.o")
        let project = CleanupPath.fileURL(f.base.appending(path: "\(root)/App-\(hash)"))
        #expect(TemporaryBuildOutput.kind(of: project, home: f.base) == .xcodeProjectBuild)
        #expect(TemporaryBuildOutput.kind(of: f.base.appending(path: "\(root)/ModuleCache.noindex"), home: f.base) == nil)
        #expect(TemporaryBuildOutput.kind(of: f.base.appending(path: "\(root)/NoPlist-\(hash)"), home: f.base) == nil)
        #expect(TemporaryBuildInspector.inspect(project, activity: .idle, now: f.later(hours: 12), home: f.base) == nil)
        let review = try #require(TemporaryBuildInspector.inspect(project, activity: .idle, now: f.later(hours: 30), home: f.base))
        #expect(review.risk == .medium)
        let routine = try #require(TemporaryBuildInspector.inspect(project, activity: .idle, now: f.later(hours: 80), home: f.base))
        #expect(routine.risk == .low)
        try SafetyPolicy(home: f.base, now: f.later(hours: 80)).validate(routine)
        // A build that names the folder keeps it.
        let busy = CleanupActivity(paths: [project.path])
        #expect(TemporaryBuildInspector.inspect(project, activity: busy, now: f.later(hours: 80), home: f.base) == nil)
    }

    @Test func compiledFilesRuleHandsOnlyAcceptedProjectsToTheWholeFolderRule() throws {
        let f = try GeneratedCleanupFixture(relative: "Library/Developer/Xcode/DerivedData"); defer { f.remove() }
        let workspace = f.home.appending(path: "Developer/LiveApp/App.xcodeproj")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace.path], format: .xml, options: 0)
        try f.write("App-\(hash)/info.plist", data: plist)
        try f.write("App-\(hash)/Build/Intermediates.noindex/a.o")
        try f.write("NoPlist-\(hash)/Build/Intermediates.noindex/c.o")
        try f.write("wt-reflex/Build/Intermediates.noindex/b.o")
        func read(hoursLater: Double, activity: CleanupActivity = .idle) throws -> [String] {
            let cutoff = Date().addingTimeInterval(hoursLater * 3_600)
            return try GeneratedFileInventory.read(f.root, rule: .buildArtifacts, cutoff: cutoff, activity: .perChild,
                handsOff: GeneratedFileDeleter.wholeFolderRule(activity: activity, cutoff: cutoff, home: f.home)).entries.map(\.path)
        }
        let all = ["App-\(hash)/Build/Intermediates.noindex/a.o", "NoPlist-\(hash)/Build/Intermediates.noindex/c.o",
                   "wt-reflex/Build/Intermediates.noindex/b.o"]
        // Two hours later: the project changed within a day, so its compiled files stay with this rule.
        #expect(try read(hoursLater: 2) == all)
        // Two days later: the whole folder is still medium risk, so its low-risk compiled files stay eligible for auto-cleanup.
        #expect(try read(hoursLater: 48) == all)
        // Four days later: only the low-risk whole-folder project leaves this rule.
        #expect(try read(hoursLater: 80) == Array(all.dropFirst()))
        // A build that uses the project keeps it out of the whole-folder rule, so its files stay here.
        let project = f.root.appending(path: "App-\(hash)").path
        #expect(try read(hoursLater: 80, activity: CleanupActivity(paths: [project])) == all)

        // An orphaned DerivedData project is already low risk after 2 hours, so it is handed off immediately.
        let orphaned = "Deleted-\(hash)"
        let missingPlist = try PropertyListSerialization.data(
            fromPropertyList: ["WorkspacePath": f.home.appending(path: "Developer/Missing/App.xcodeproj").path],
            format: .xml, options: 0
        )
        try f.write("\(orphaned)/info.plist", data: missingPlist)
        try f.write("\(orphaned)/Build/Intermediates.noindex/d.o")
        #expect(try read(hoursLater: 2) == all)
    }

    @Test func onlyAScanThatOffersWholeFoldersHandsProjectsOff() throws {
        let f = try GeneratedCleanupFixture(relative: "Library/Developer/Xcode/DerivedData"); defer { f.remove() }
        try f.write("App-\(hash)/info.plist")
        try f.write("App-\(hash)/Build/Intermediates.noindex/a.o")

        // At 48h (medium whole-folder), even a scan that hands off low-risk whole folders keeps compiled files in low-risk cleanup.
        let twoDaysCutoff = Date().addingTimeInterval(47 * 3_600)
        let twoDaysPolicy = SafetyPolicy(home: f.home, now: twoDaysCutoff.addingTimeInterval(GeneratedCleanupPolicy.minimumAge))
        let scanAtTwoDays = try #require(try GeneratedFileDeleter.inspect(f.root, name: "DerivedData", category: .build,
            rule: .buildArtifacts, activity: .idle, cutoff: twoDaysCutoff, policy: twoDaysPolicy, handsOffWholeFolders: true))
        #expect(scanAtTwoDays.generatedSnapshot?.fileCount == 1)

        // At 80h (low whole-folder), a schedule keeps compiled files while a scan hands off to the whole-folder rule.
        let fourDaysCutoff = Date().addingTimeInterval(79 * 3_600)
        let fourDaysPolicy = SafetyPolicy(home: f.home, now: fourDaysCutoff.addingTimeInterval(GeneratedCleanupPolicy.minimumAge))
        let schedule = try #require(try GeneratedFileDeleter.inspect(f.root, name: "DerivedData", category: .build,
            rule: .buildArtifacts, activity: .idle, cutoff: fourDaysCutoff, policy: fourDaysPolicy))
        #expect(schedule.generatedSnapshot?.fileCount == 1 && schedule.generatedSnapshot?.handsOffWholeFolders == nil)
        let scan = try GeneratedFileDeleter.inspect(f.root, name: "DerivedData", category: .build,
            rule: .buildArtifacts, activity: .idle, cutoff: fourDaysCutoff, policy: fourDaysPolicy, handsOffWholeFolders: true)
        #expect(scan == nil)
    }

    @Test func manualReviewBatchDeletesDerivedDataAnd48hProjectFolderWithoutConflict() async throws {
        // Case 1: DerivedData's generated files live entirely inside the selected 48h project folder.
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derivedRel = "Library/Developer/Xcode/DerivedData"
            let projectRel = "\(derivedRel)/App-\(hash)"
            try f.write("\(projectRel)/info.plist")
            try f.write("\(projectRel)/Build/Intermediates.noindex/a.o", bytes: 8_192)
            let derivedRoot = CleanupPath.fileURL(f.base.appending(path: derivedRel))
            let projectURL = CleanupPath.fileURL(f.base.appending(path: projectRel))

            let scanTime = f.later(hours: 48)
            let policy = SafetyPolicy(home: f.base, now: scanTime)
            let projectCandidate = try #require(TemporaryBuildInspector.inspect(projectURL, activity: .idle, now: scanTime, home: f.base))
            #expect(projectCandidate.risk == .medium)
            let generatedCandidate = try #require(try GeneratedFileDeleter.inspect(
                derivedRoot, name: "Xcode generated files", category: .build, rule: .buildArtifacts,
                activity: .idle, cutoff: scanTime.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge),
                policy: policy, handsOffWholeFolders: true
            ))

            let service = CleanupService(logger: CleanupLogger(directory: try f.folder("logs")),
                                         home: f.base, now: { scanTime }, activity: { .idle })
            // Put generated ancestor before child item to mirror size-sorted manual selection order.
            let report = await service.delete([generatedCandidate, projectCandidate], trigger: .manual)
            #expect(report.failures.isEmpty)
            #expect(!f.exists(projectURL))
            #expect(report.items[0].note == "Already removed with a selected project folder.")
        }

        // Case 2: Sibling generated files outside the deleted project are still cleaned.
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derivedRel = "Library/Developer/Xcode/DerivedData"
            let projectRel = "\(derivedRel)/App-\(hash)"
            try f.write("\(projectRel)/info.plist")
            try f.write("\(projectRel)/Build/Intermediates.noindex/a.o", bytes: 8_192)
            let sharedPCM = try f.write("\(derivedRel)/ModuleCache.noindex/a.pcm", bytes: 8_192)
            let derivedRoot = CleanupPath.fileURL(f.base.appending(path: derivedRel))
            let projectURL = CleanupPath.fileURL(f.base.appending(path: projectRel))

            let scanTime = f.later(hours: 48)
            let policy = SafetyPolicy(home: f.base, now: scanTime)
            let projectCandidate = try #require(TemporaryBuildInspector.inspect(projectURL, activity: .idle, now: scanTime, home: f.base))
            let generatedCandidate = try #require(try GeneratedFileDeleter.inspect(
                derivedRoot, name: "Xcode generated files", category: .build, rule: .buildArtifacts,
                activity: .idle, cutoff: scanTime.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge),
                policy: policy, handsOffWholeFolders: true
            ))

            let service = CleanupService(logger: CleanupLogger(directory: try f.folder("logs2")),
                                         home: f.base, now: { scanTime }, activity: { .idle })
            let report = await service.delete([generatedCandidate, projectCandidate], trigger: .manual)
            #expect(report.failures.isEmpty)
            #expect(!f.exists(projectURL))
            #expect(!f.exists(sharedPCM))
        }

        // Case 3: Interleaved global barrier (simulatorDevices) between generated ancestor and child project must not deadlock.
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derivedRel = "Library/Developer/Xcode/DerivedData"
            let projectRel = "\(derivedRel)/App-\(hash)"
            try f.write("\(projectRel)/info.plist")
            try f.write("\(projectRel)/Build/Intermediates.noindex/a.o", bytes: 8_192)
            let derivedRoot = CleanupPath.fileURL(f.base.appending(path: derivedRel))
            let projectURL = CleanupPath.fileURL(f.base.appending(path: projectRel))
            let scanTime = f.later(hours: 48)
            let policy = SafetyPolicy(home: f.base, now: scanTime)
            let projectCandidate = try #require(TemporaryBuildInspector.inspect(projectURL, activity: .idle, now: scanTime, home: f.base))
            let generatedCandidate = try #require(try GeneratedFileDeleter.inspect(
                derivedRoot, name: "Xcode generated files", category: .build, rule: .buildArtifacts,
                activity: .idle, cutoff: scanTime.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge),
                policy: policy, handsOffWholeFolders: true
            ))
            let barrier = CleanupCandidate(
                url: f.base.appending(path: "Library/Developer/CoreSimulator/Devices"),
                name: "Simulators", category: .simulator, size: 0, risk: .low,
                reason: "Barrier fixture", deletionMode: .simulatorDevices
            )
            let executed = LockIsolated<[UUID]>([])
            let service = CleanupService(logger: CleanupLogger(directory: try f.folder("logs3")),
                                         remove: { candidate, _ in
                                             executed.withValue { $0.append(candidate.id) }
                                             return CleanupRemoval(removedBytes: 0, skippedFiles: 0)
                                         })
            let report = await service.delete([generatedCandidate, barrier, projectCandidate], trigger: .manual)
            #expect(report.items.count == 3)
            #expect(report.failures.isEmpty)
            #expect(executed.value == [barrier.id, projectCandidate.id, generatedCandidate.id])
        }
    }

    @Test func discoversIndividualXcodeArchivesAsReviewOnlyArchives() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let archiveRel = "Library/Developer/Xcode/Archives/2026-11-18/SwingCoach.xcarchive"
        try f.write("\(archiveRel)/Info.plist", bytes: 128)
        try f.write("\(archiveRel)/Products/Applications/SwingCoach.app/SwingCoach", bytes: 8_192)
        let archiveURL = CleanupPath.fileURL(f.base.appending(path: archiveRel))
        #expect(TemporaryBuildOutput.kind(of: archiveURL, home: f.base) == .xcodeArchive)
        #expect(AgentWorkspaceDiscovery.folders(home: f.base).contains(archiveURL))

        // Too recent at 12h; offered only at .medium risk at 30h and 30 days.
        #expect(TemporaryBuildInspector.inspect(archiveURL, activity: .idle, now: f.later(hours: 12), home: f.base) == nil)
        let after30h = try #require(TemporaryBuildInspector.inspect(archiveURL, activity: .idle, now: f.later(hours: 30), home: f.base))
        #expect(after30h.category == .archive && after30h.risk == .medium && after30h.deletionMode == .item)
        let after30d = try #require(TemporaryBuildInspector.inspect(archiveURL, activity: .idle, now: f.later(hours: 24 * 30), home: f.base))
        #expect(after30d.risk == .medium)
        try SafetyPolicy(home: f.base, now: f.later(hours: 24 * 30)).validate(after30d)
        try TemporaryBuildInspector.verifyBeforeDeletion(after30d, activity: .idle, now: f.later(hours: 24 * 30), home: f.base)

        let diag = PathDiagnostics.explain(archiveURL.path, activity: .idle, now: f.later(hours: 30), home: f.base)
        #expect(diag.verdict == .eligible && diag.risk == "medium")
    }
}
