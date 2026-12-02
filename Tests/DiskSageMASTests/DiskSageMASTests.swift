import Darwin
import Foundation
import Testing
@testable import DiskSage

struct DiskSageMASTests {
    @Test func masDistributionFlagsMatchAppStoreConfiguration() {
        #expect(AppDistribution.isMacAppStore)
        #expect(!AppDistribution.defaultAutomaticCleanupEnabled)
        #expect(AppDistribution.movesDeletedItemsToTrash)
        #expect(!AppDistribution.supportsMCP)
        #expect(!AppDistribution.supportsCLISymlink)
        #expect(!AppDistribution.supportsWorktrees)
        #expect(!AppDistribution.supportsSimulators)
        #expect(!AppDistribution.supportsExternalSubprocesses)
        #expect(AppDistribution.supportedProviders == [.apple])
        #expect(AppDistribution.defaultAgentProvider == .apple)
        #expect(!ReviewCategoryFilter.availableCases.contains(.simulator))
    }

    @Test func sandboxedActivityCheckAndContainerRulesPathWorkWithoutSubprocesses() throws {
        let activity = try CleanupActivity.capture()
        #expect(activity.paths.isEmpty)

        let rulesURL = ProjectCacheRulesLoader.configURL()
        #expect(rulesURL.path.hasSuffix("/Library/Application Support/DiskSage/rules.json"))
    }

    @Test func disallowedAdvisorsAndCleanupModesFailClosedInMAS() async throws {
        let candidate = CleanupCandidate(
            url: URL(fileURLWithPath: "/private/tmp/dummy"),
            name: "Dummy",
            category: .build,
            size: 1024,
            risk: .low,
            reason: "Fixture"
        )
        for provider in [AgentProvider.claude, .codex, .ollama] {
            let readiness = await AgentReadinessClient().check(AgentConfiguration(provider: provider))
            #expect(!readiness.isReady)
            do {
                _ = try await AgentAdvisor().recommend(
                    candidates: [candidate],
                    configuration: AgentConfiguration(provider: provider)
                )
                Issue.record("Expected \(provider.rawValue) to be blocked in MAS")
            } catch {}
        }

        let root = CleanupPath.fileURL(FileManager.default.temporaryDirectory)
            .appending(path: "DS-mas-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "tool", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let policy = SafetyPolicy(home: root, authorizedRoots: [root])
        for mode in [DeletionMode.simulatorDevice, .simulatorRuntime, .toolCommand, .simulatorDevices] {
            let item = CleanupCandidate(
                url: target,
                name: "Item",
                category: .cache,
                size: 100,
                risk: .medium,
                reason: "Fixture",
                identity: FileIdentity(device: 1, inode: 1),
                deletionMode: mode
            )
            #expect(throws: SafetyPolicyError.self) {
                try policy.validate(item)
            }
        }
    }

    @Test func masScheduledFolderScanAndCleanupMovesToTrash() async throws {
        let root = CleanupPath.fileURL(FileManager.default.temporaryDirectory)
            .appending(path: "DS-mas-sched-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "authorized", directoryHint: .isDirectory)
        let trash = root.appending(path: "MockTrash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let file = folder.appending(path: "disposable.txt")
        try Data("disposable".utf8).write(to: file)

        let bookmark = try SandboxBookmarkStore.makeBookmark(for: folder)
        let identity = try ScheduledFolderPolicy.identity(of: folder, home: root, anchorRoot: folder)
        let schedule = CleanupSchedule(folder: folder, folderIdentity: identity, scope: .folderContents, bookmarkData: bookmark)

        let repository = CleanupScheduleRepository(fileURL: root.appending(path: "schedules.json"))
        try repository.save([schedule])
        let logger = CleanupLogger(directory: root.appending(path: "logs"))

        let targets = try ScheduledFolderPolicy.scan(schedule, home: root, activity: { .idle })
        #expect(targets.count == 1)

        let report = await ScheduledFolderPolicy.delete(
            schedule,
            candidates: targets,
            repository: repository,
            logger: logger,
            home: root,
            trash: { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            },
            progress: { _ in }
        )
        #expect(report.failures.isEmpty)
        #expect(report.loggingError == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: trash.appending(path: "disposable.txt").path))
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func masScheduleClientValidateUsesScheduleBookmarkInAppSandbox() throws {
        let root = CleanupPath.fileURL(FileManager.default.temporaryDirectory)
            .appending(path: "DS-mas-validate-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: folder.appending(path: "entry.txt"))

        let bookmark = try SandboxBookmarkStore.makeBookmark(for: folder)
        let identity = try SandboxBookmarkStore.withBookmarkAccess(bookmark) { anchor in
            try ScheduledFolderPolicy.identity(of: folder, scope: .folderContents, home: root, anchorRoot: anchor)
        }
        let validSchedule = CleanupSchedule(
            folder: folder,
            folderIdentity: identity,
            scope: .folderContents,
            bookmarkData: bookmark
        )
        try ScheduleClient.liveValue.validate(validSchedule)

        let unbookmarkedSchedule = CleanupSchedule(
            folder: folder,
            folderIdentity: identity,
            scope: .folderContents,
            bookmarkData: nil
        )
        #expect(throws: FeatureFailure.self) {
            try ScheduleClient.liveValue.validate(unbookmarkedSchedule)
        }
    }

    @Test func masDerivedDataOrphanedWorkspaceScanAndDeleteStayConsistent() async throws {
        let root = CleanupPath.fileURL(FileManager.default.temporaryDirectory)
            .appending(path: "DS-mas-orphan-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let hash = "fsimadikzvgqalcrcjftffgsluzr"
        let derivedData = root.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory)
        let projectFolder = derivedData.appending(path: "OrphanApp-\(hash)", directoryHint: .isDirectory)
        let intermediates = projectFolder.appending(path: "Build/Intermediates.noindex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: intermediates, withIntermediateDirectories: true)

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["WorkspacePath": root.appending(path: "DeletedApp/App.xcodeproj").path],
            format: .xml,
            options: 0
        )
        try plistData.write(to: projectFolder.appending(path: "info.plist"))
        try Data(repeating: 0xAA, count: 4096).write(to: intermediates.appending(path: "a.o"))

        let twoHours = Date().addingTimeInterval(2 * 3_600)
        #expect(TemporaryBuildInspector.inspect(
            projectFolder,
            activity: .idle,
            now: twoHours,
            home: root,
            authorizedRoots: [derivedData]
        ) == nil)

        let twoDays = Date().addingTimeInterval(2 * 86_400)
        let candidate = try #require(TemporaryBuildInspector.inspect(
            projectFolder,
            activity: .idle,
            now: twoDays,
            home: root,
            authorizedRoots: [derivedData]
        ))
        #expect(candidate.risk == .medium)
        try TemporaryBuildInspector.verifyBeforeDeletion(candidate, activity: .idle, now: twoDays, home: root)

        let trashRoot = root.appending(path: "MockTrash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        let store = SandboxBookmarkStore(
            fileURL: root.appending(path: "authorized-folders.json"),
            notifyChanges: false
        )
        try store.add(derivedData)
        let service = CleanupService(
            logger: CleanupLogger(directory: root.appending(path: "logs")),
            home: root,
            now: { twoDays },
            activity: { .idle },
            bookmarkStore: store,
            trash: { url in
                try FileManager.default.moveItem(at: url, to: trashRoot.appending(path: url.lastPathComponent))
            }
        )
        let report = await service.delete([candidate], trigger: .manual, progress: { _ in })
        #expect(report.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: projectFolder.path))
        #expect(FileManager.default.fileExists(atPath: trashRoot.appending(path: projectFolder.lastPathComponent).path))
    }
}
