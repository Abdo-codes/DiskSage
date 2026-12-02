import ComposableArchitecture
import Darwin
import Foundation
import Testing
@testable import DiskSage

struct SandboxMASCoreTests {
    @Test func bookmarkStoreAddsDedupesRejectsSystemRootsAndBalancesAccessEvenOnThrow() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-bookmark-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dev = root.appending(path: "Developer", directoryHint: .isDirectory)
        let project = dev.appending(path: "MyApp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let started = LockIsolated<[String]>([])
        let stopped = LockIsolated<[String]>([])
        let store = SandboxBookmarkStore(
            fileURL: root.appending(path: "state/authorized-folders.json"),
            createBookmark: { Data($0.path.utf8) },
            resolveBookmark: { data in
                let path = String(decoding: data, as: UTF8.self)
                return (URL(fileURLWithPath: path, isDirectory: true), false)
            },
            startAccess: { url in
                started.withValue { $0.append(url.path) }
                return true
            },
            stopAccess: { url in
                stopped.withValue { $0.append(url.path) }
            },
            notifyChanges: false
        )

        #expect(throws: FeatureFailure.self) { try store.add(URL(fileURLWithPath: "/")) }
        #expect(throws: FeatureFailure.self) { try store.add(URL(fileURLWithPath: "/System/Library")) }
        #expect(throws: FeatureFailure.self) { try store.add(URL(fileURLWithPath: "/Applications")) }

        try store.add(dev)
        try store.add(dev) // deduplicates by canonical path
        try store.add(project)
        #expect(store.folders().map(\.path) == [dev.path, project.path].sorted())

        // withAccess picks the deepest covering root.
        let picked = try store.withAccess(to: project.appending(path: ".build")) { $0.path }
        #expect(picked == project.path)
        #expect(started.value == [project.path])
        #expect(stopped.value == [project.path])

        // Rejects uncovered paths without starting access.
        #expect(throws: FeatureFailure.self) {
            try store.withAccess(to: root.appending(path: "Other")) { _ in }
        }

        // Balanced stopAccess even when body throws.
        struct TestAbort: Error {}
        #expect(throws: TestAbort.self) {
            try store.withActiveAccess { urls in
                #expect(urls.count == 2)
                throw TestAbort()
            }
        }
        #expect(stopped.value.count == 3)
        #expect(started.value.count == 3)

        try store.remove(path: project.path)
        #expect(store.folders().map(\.path) == [dev.path])
    }

    @Test func trashDeletionServiceStagesGeneratedFilesAndMovesSingleFolderToTrash() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-trash-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let build = root.appending(path: "App/.build", directoryHint: .isDirectory)
        let debugDir = build.appending(path: "debug", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)

        let oldObject = debugDir.appending(path: "old.o")
        let changedObject = debugDir.appending(path: "changed.o")
        let sourceFile = debugDir.appending(path: "Keep.swift")
        try Data(repeating: 0xAA, count: 4096).write(to: oldObject)
        try Data(repeating: 0xBB, count: 4096).write(to: changedObject)
        try Data("struct Keep {}".utf8).write(to: sourceFile)

        let now = Date().addingTimeInterval(3 * 3600)
        let cutoff = now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge)

        let candidate = try #require(try GeneratedFileDeleter.inspect(
            build,
            name: "App/.build",
            category: .build,
            rule: .buildArtifacts,
            activity: .idle,
            cutoff: cutoff,
            policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
            anchorRoot: root
        ))
        #expect(candidate.generatedSnapshot?.fileCount == 2)

        // Mutate `changed.o` so its stamp changes while remaining older than the simulated `cutoff`.
        try Data(repeating: 0xCC, count: 8192).write(to: changedObject)

        // Lock directory permissions (0o555) to verify owner-writable restoration + Trash staging.
        #expect(chmod(debugDir.path, 0o555) == 0)
        defer { _ = chmod(debugDir.path, 0o755) }

        let trashed = LockIsolated<[URL]>([])
        let trashRoot = root.appending(path: "MockTrash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        var removedCount = 0
        let removal = try TrashDeletionService.trashGeneratedFiles(
            candidate,
            policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
            activity: { .idle },
            anchorRoot: root,
            now: { now },
            entryRemoved: { removedCount += 1 },
            trash: { url in
                trashed.withValue { $0.append(url) }
                try FileManager.default.moveItem(at: url, to: trashRoot.appending(path: url.lastPathComponent))
            }
        )

        #expect(removedCount == 1)
        #expect(removal.removedBytes > 0)
        #expect(removal.skippedFiles == 1)
        #expect(trashed.value.count == 1)
        let stagedName = try #require(trashed.value.first?.lastPathComponent)
        #expect(stagedName.hasPrefix(".DiskSage-Trash-"))
        #expect(FileManager.default.fileExists(atPath: trashRoot.appending(path: "\(stagedName)/debug/old.o").path))
        #expect(!FileManager.default.fileExists(atPath: oldObject.path))
        #expect(FileManager.default.fileExists(atPath: changedObject.path))
        #expect(FileManager.default.fileExists(atPath: sourceFile.path))

        var info = stat()
        #expect(lstat(debugDir.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o555)
    }

    @Test func trashItemRefusesAnchorRootAndTrashContentsPreservesParent() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-trash-item-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appending(path: "cache", directoryHint: .isDirectory)
        let nestedFile = child.appending(path: "entry.bin")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: nestedFile)

        let rootCandidate = CleanupCandidate(
            url: root, name: "root", category: .cache, size: 1, risk: .medium, reason: "Fixture",
            identity: try fileIdentity(of: root), deletionMode: .item
        )
        #expect(throws: SafetyPolicyError.self) {
            try TrashDeletionService.trashItem(rootCandidate, anchorRoot: root, entryRemoved: {}, trash: { _ in })
        }

        let contentsCandidate = CleanupCandidate(
            url: child, name: "cache", category: .cache, size: 7, risk: .low, reason: "Fixture",
            identity: try fileIdentity(of: child), deletionMode: .contents
        )
        let moved = LockIsolated<[String]>([])
        try TrashDeletionService.trashContents(contentsCandidate, anchorRoot: root, entryRemoved: {}) { url in
            moved.withValue { $0.append(url.lastPathComponent) }
            try FileManager.default.removeItem(at: url)
        }
        #expect(moved.value == ["entry.bin"])
        #expect(FileManager.default.fileExists(atPath: child.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: child.path).isEmpty)
    }

    @Test func sandboxDiskScannerScansAuthorizedFoldersWithoutSubprocesses() throws {
        let emptyReport = SandboxDiskScanner.scan(grantedRoots: [], activity: .idle)
        #expect(emptyReport.candidates.isEmpty)
        #expect(emptyReport.warnings.count == 1)

        let home = URL(fileURLWithPath: "/private/tmp/DS-mas-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let dev = home.appending(path: "Developer", directoryHint: .isDirectory)
        let buildDir = dev.appending(path: "SwiftApp/.build/debug", directoryHint: .isDirectory)
        let nodeModules = dev.appending(path: "WebApp/node_modules", directoryHint: .isDirectory)
        let gitInsideCache = dev.appending(path: "DirtyApp/node_modules/.git", directoryHint: .isDirectory)
        let elixirRel = dev.appending(path: "ElixirApp/_build/prod/rel", directoryHint: .isDirectory)
        let keptBuild = dev.appending(path: "KeptApp/.build/debug", directoryHint: .isDirectory)
        let cargo = home.appending(path: ".cargo/registry", directoryHint: .isDirectory)
        let swiftpmMirrors = home.appending(path: "Library/Caches/org.swift.swiftpm/repositories", directoryHint: .isDirectory)

        for dir in [buildDir, nodeModules, gitInsideCache, elixirRel, keptBuild, cargo, swiftpmMirrors] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: dev.appending(path: "WebApp/package.json"))
        try Data("{}".utf8).write(to: dev.appending(path: "DirtyApp/package.json"))
        try Data("defmodule Mixfile do end".utf8).write(to: dev.appending(path: "ElixirApp/mix.exs"))

        try Data(repeating: 0x2A, count: 8192).write(to: buildDir.appending(path: "main.o"))
        try Data(repeating: 0x2A, count: 8192).write(to: nodeModules.appending(path: "bundle.js"))
        try Data(repeating: 0x2A, count: 8192).write(to: dev.appending(path: "DirtyApp/node_modules/dirty.js"))
        try Data(repeating: 0x2A, count: 8192).write(to: elixirRel.appending(path: "cookie"))
        try Data(repeating: 0x2A, count: 8192).write(to: keptBuild.appending(path: "kept.o"))
        try Data(repeating: 0x2A, count: 8192).write(to: cargo.appending(path: "crate.tar.gz"))
        try Data(repeating: 0x2A, count: 8192).write(to: swiftpmMirrors.appending(path: "mirror.bin"))

        let futureNow = Date().addingTimeInterval(30 * 3600)
        let keep = KeepRules(paths: [dev.appending(path: "KeptApp").path])
        let report = SandboxDiskScanner.scan(
            grantedRoots: [dev, cargo, swiftpmMirrors],
            realHome: home,
            rules: .default,
            keep: keep,
            activity: .idle,
            minimumProjectBytes: 1024,
            minimumEcosystemBytes: 1024,
            now: futureNow
        )

        let paths = Set(report.candidates.map { $0.url.path })
        #expect(paths.contains(dev.appending(path: "SwiftApp/.build").path))
        #expect(paths.contains(nodeModules.path))
        #expect(paths.contains(cargo.path))
        #expect(!paths.contains(dev.appending(path: "DirtyApp/node_modules").path))
        #expect(!paths.contains(dev.appending(path: "ElixirApp/_build").path))
        #expect(!paths.contains(dev.appending(path: "KeptApp/.build").path))
        #expect(!paths.contains(swiftpmMirrors.path))

        let nodeCandidate = try #require(report.candidates.first { $0.url.path == nodeModules.path })
        #expect(nodeCandidate.deletionMode == .projectCache)
        #expect(nodeCandidate.risk == .medium)
        #expect(nodeCandidate.reason.contains("Moves to Trash"))
    }

    @Test func sandboxedActivityDetectsRunningAppsAndBrowserCaches() {
        let activity = CleanupActivity.captureSandboxed(runningApps: ["Xcode", "Visual Studio Code"])
        #expect(activity.isSandboxed)
        #expect(activity.commands.contains("Xcode"))
        #expect(activity.commands.contains("xcodebuild"))
        #expect(activity.commands.contains("Code"))

        let vsCodeCache = URL(fileURLWithPath: "/Users/dev/Library/Application Support/Code/Cache", isDirectory: true)
        let cursorCache = URL(fileURLWithPath: "/Users/dev/Library/Application Support/Cursor/Cache", isDirectory: true)
        #expect(activity.contains(vsCodeCache, rule: .browserCache))
        #expect(!activity.contains(cursorCache, rule: .browserCache))
    }

    @Test func sandboxedXcodeActivityProtectsBuildOutputsInScanAndDeletion() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-xcode-activity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hash = "fsimadikzvgqalcrcjftffgsluzr"
        let derivedData = root.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory)
        let projectFolder = derivedData.appending(path: "MyApp-\(hash)", directoryHint: .isDirectory)
        let intermediates = projectFolder.appending(path: "Build/Intermediates.noindex", directoryHint: .isDirectory)
        let swiftBuild = root.appending(path: "Developer/MyApp/.build", directoryHint: .isDirectory)
        let resultBundle = root.appending(path: "Developer/MyApp/Test.xcresult", directoryHint: .isDirectory)
        let nodeModules = root.appending(path: "Developer/WebApp/node_modules", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: intermediates, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: swiftBuild, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resultBundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["WorkspacePath": root.appending(path: "Developer/MyApp/MyApp.xcodeproj").path],
            format: .xml,
            options: 0
        )
        try plistData.write(to: projectFolder.appending(path: "info.plist"))
        try Data(repeating: 0xAA, count: 4096).write(to: intermediates.appending(path: "a.o"))

        let sandboxedXcode = CleanupActivity.captureSandboxed(runningApps: ["com.apple.dt.Xcode"])
        #expect(sandboxedXcode.isSandboxed)
        #expect(sandboxedXcode.commands.contains("Xcode"))
        #expect(sandboxedXcode.commands.contains("xcodebuild"))
        #expect(sandboxedXcode.commands.contains("swift-build"))
        #expect(sandboxedXcode.contains(derivedData, rule: .buildArtifacts))
        #expect(sandboxedXcode.contains(derivedData, rule: nil))
        #expect(sandboxedXcode.contains(projectFolder, rule: nil))
        #expect(sandboxedXcode.contains(swiftBuild, rule: .buildArtifacts))
        #expect(sandboxedXcode.contains(swiftBuild, rule: nil))
        #expect(sandboxedXcode.contains(resultBundle, rule: nil))
        #expect(!sandboxedXcode.contains(nodeModules, rule: nil))

        // Direct mode (non-sandboxed lsof) preserves per-path precision.
        let nonSandboxedXcode = CleanupActivity(paths: [], commands: ["Xcode"])
        #expect(!nonSandboxedXcode.contains(projectFolder, rule: nil))

        let fourDays = Date().addingTimeInterval(4 * 86_400)
        #expect(TemporaryBuildInspector.inspect(
            projectFolder,
            activity: sandboxedXcode,
            now: fourDays,
            home: root,
            authorizedRoots: [derivedData]
        ) == nil)

        let candidate = try #require(TemporaryBuildInspector.inspect(
            projectFolder,
            activity: .idle,
            now: fourDays,
            home: root,
            authorizedRoots: [derivedData]
        ))
        #expect(throws: FeatureFailure.self) {
            try TemporaryBuildInspector.verifyBeforeDeletion(candidate, activity: sandboxedXcode, now: fourDays, home: root)
        }
    }

    @Test func safetyPolicyEnforcesAuthorizedRootsContainment() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-policy-auth-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let granted = root.appending(path: "Granted", directoryHint: .isDirectory)
        let outside = root.appending(path: "Outside/.build", directoryHint: .isDirectory)
        let insideBuild = granted.appending(path: "Project/.build", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: insideBuild, withIntermediateDirectories: true)

        let policy = SafetyPolicy(home: root, authorizedRoots: [granted])
        let outsideCandidate = CleanupCandidate(
            url: outside, name: "Outside", category: .build, size: 100, risk: .medium, reason: "Fixture",
            identity: try fileIdentity(of: outside), deletionMode: .item
        )
        #expect(throws: SafetyPolicyError.self) { try policy.validate(outsideCandidate) }

        let grantedAsItem = CleanupCandidate(
            url: granted, name: "Granted", category: .build, size: 100, risk: .medium, reason: "Fixture",
            identity: try fileIdentity(of: granted), deletionMode: .item
        )
        #expect(throws: SafetyPolicyError.self) { try policy.validate(grantedAsItem) }

        let validInside = CleanupCandidate(
            url: insideBuild, name: "Project/.build", category: .build, size: 100, risk: .medium, reason: "Fixture",
            identity: try fileIdentity(of: insideBuild), deletionMode: .item
        )
        try policy.validate(validInside)
    }

    @Test func trashDeletionServiceDoesNotMisreportOrDoubleTrashWhenTrashFailsAfterStaging() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-trash-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let build = root.appending(path: "App/.build", directoryHint: .isDirectory)
        let debugDir = build.appending(path: "debug", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)

        let oldObject = debugDir.appending(path: "old.o")
        try Data(repeating: 0xAA, count: 4096).write(to: oldObject)
        let now = Date().addingTimeInterval(3 * 3600)
        let cutoff = now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge)

        let candidate = try #require(try GeneratedFileDeleter.inspect(
            build,
            name: "App/.build",
            category: .build,
            rule: .buildArtifacts,
            activity: .idle,
            cutoff: cutoff,
            policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
            anchorRoot: root
        ))

        #expect(chmod(debugDir.path, 0o555) == 0)
        defer { _ = chmod(debugDir.path, 0o755) }

        struct TrashFailure: Error, Equatable {}
        let trashCalls = LockIsolated<Int>(0)
        do {
            _ = try TrashDeletionService.trashGeneratedFiles(
                candidate,
                policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
                activity: { .idle },
                anchorRoot: root,
                now: { now },
                entryRemoved: {},
                trash: { _ in
                    trashCalls.withValue { $0 += 1 }
                    throw TrashFailure()
                }
            )
            Issue.record("Expected TrashFailure to be thrown")
        } catch is PartialCleanupFailure {
            Issue.record("Must not throw PartialCleanupFailure when trash fails after staging")
        } catch is TrashFailure {
            #expect(trashCalls.value == 1)
            #expect(FileManager.default.fileExists(atPath: oldObject.path))
            let remaining = try FileManager.default.contentsOfDirectory(atPath: build.path)
            #expect(!remaining.contains(where: { $0.hasPrefix(".DiskSage-Trash-") }))
            var info = stat()
            #expect(lstat(debugDir.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o555)
        }
    }

    @Test func trashDeletionServiceMidStagingFailureHandlesTrashOutcome() throws {
        struct MidAbort: Error {}
        struct TrashFailure: Error {}

        // 1. Mid-staging error + trash failure must throw the staging error once, not PartialCleanupFailure.
        do {
            let root = URL(fileURLWithPath: "/private/tmp/DS-mid-fail-1-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let build = root.appending(path: "App/.build", directoryHint: .isDirectory)
            let debugDir = build.appending(path: "debug", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)

            for name in ["a.o", "b.o"] {
                try Data(repeating: 0x2A, count: 4096).write(to: debugDir.appending(path: name))
            }
            let now = Date().addingTimeInterval(3 * 3600)
            let cutoff = now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge)
            let candidate = try #require(try GeneratedFileDeleter.inspect(
                build,
                name: "App/.build",
                category: .build,
                rule: .buildArtifacts,
                activity: .idle,
                cutoff: cutoff,
                policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
                anchorRoot: root
            ))

            let trashCalls = LockIsolated<Int>(0)
            do {
                _ = try TrashDeletionService.trashGeneratedFiles(
                    candidate,
                    policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
                    activity: { .idle },
                    anchorRoot: root,
                    now: { now },
                    beforeEntry: { index in
                        if index == 1 { throw MidAbort() }
                    },
                    entryRemoved: {},
                    trash: { _ in
                        trashCalls.withValue { $0 += 1 }
                        throw TrashFailure()
                    }
                )
                Issue.record("Expected MidAbort to be thrown")
            } catch is PartialCleanupFailure {
                Issue.record("Must not report PartialCleanupFailure when staging trash fails")
            } catch is MidAbort {
                #expect(trashCalls.value == 1)
                #expect(FileManager.default.fileExists(atPath: debugDir.appending(path: "a.o").path))
                #expect(FileManager.default.fileExists(atPath: debugDir.appending(path: "b.o").path))
                let remaining = try FileManager.default.contentsOfDirectory(atPath: build.path)
                #expect(!remaining.contains(where: { $0.hasPrefix(".DiskSage-Trash-") }))
            }
        }

        // 2. Mid-staging error + trash success reports PartialCleanupFailure with moved file count.
        do {
            let root = URL(fileURLWithPath: "/private/tmp/DS-mid-fail-2-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let build = root.appending(path: "App/.build", directoryHint: .isDirectory)
            let debugDir = build.appending(path: "debug", directoryHint: .isDirectory)
            let trashRoot = root.appending(path: "MockTrash", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

            for name in ["a.o", "b.o"] {
                try Data(repeating: 0x2A, count: 4096).write(to: debugDir.appending(path: name))
            }
            let now = Date().addingTimeInterval(3 * 3600)
            let cutoff = now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge)
            let candidate = try #require(try GeneratedFileDeleter.inspect(
                build,
                name: "App/.build",
                category: .build,
                rule: .buildArtifacts,
                activity: .idle,
                cutoff: cutoff,
                policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
                anchorRoot: root
            ))

            let trashCalls = LockIsolated<Int>(0)
            do {
                _ = try TrashDeletionService.trashGeneratedFiles(
                    candidate,
                    policy: SafetyPolicy(home: root, now: now, authorizedRoots: [root]),
                    activity: { .idle },
                    anchorRoot: root,
                    now: { now },
                    beforeEntry: { index in
                        if index == 1 { throw MidAbort() }
                    },
                    entryRemoved: {},
                    trash: { url in
                        trashCalls.withValue { $0 += 1 }
                        try FileManager.default.moveItem(at: url, to: trashRoot.appending(path: url.lastPathComponent))
                    }
                )
                Issue.record("Expected PartialCleanupFailure to be thrown")
            } catch let partial as PartialCleanupFailure {
                #expect(partial.removedFiles == 1)
                #expect(partial.removedBytes > 0)
                #expect(trashCalls.value == 1)
            }
        }
    }

    @Test func bookmarkStoreRejectsTargetWhenResolvedFolderMoved() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-bookmark-moved-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authorized = root.appending(path: "Authorized", directoryHint: .isDirectory)
        let relocated = root.appending(path: "Relocated", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: authorized, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: relocated, withIntermediateDirectories: true)

        let started = LockIsolated<[String]>([])
        let store = SandboxBookmarkStore(
            fileURL: root.appending(path: "state/authorized-folders.json"),
            createBookmark: { Data($0.path.utf8) },
            resolveBookmark: { _ in (relocated, false) },
            startAccess: { url in
                started.withValue { $0.append(url.path) }
                return true
            },
            stopAccess: { _ in },
            notifyChanges: false
        )

        try store.add(authorized)
        #expect(throws: FeatureFailure.self) {
            try store.withAccess(to: authorized.appending(path: "sub")) { _ in }
        }
        #expect(started.value.isEmpty)
    }

    @Test func trashContentsStopsImmediatelyWhenTargetIsReplacedWithSymlinkMidLoop() throws {
        let root = URL(fileURLWithPath: "/private/tmp/DS-trash-swap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appending(path: "cache", directoryHint: .isDirectory)
        let relocated = root.appending(path: "cache-moved", directoryHint: .isDirectory)
        let victim = root.appending(path: "victim", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: cache.appending(path: "a.bin"))
        try Data("b".utf8).write(to: cache.appending(path: "b.bin"))
        try Data("victim-b".utf8).write(to: victim.appending(path: "b.bin"))
        try Data("keep".utf8).write(to: victim.appending(path: "keep.txt"))

        let candidate = CleanupCandidate(
            url: cache,
            name: "cache",
            category: .cache,
            size: 2,
            risk: .low,
            reason: "Fixture",
            identity: try fileIdentity(of: cache),
            deletionMode: .contents
        )

        let trashedNames = LockIsolated<[String]>([])
        #expect(throws: (any Error).self) {
            try TrashDeletionService.trashContents(candidate, anchorRoot: root, entryRemoved: {}) { url in
                trashedNames.withValue { $0.append(url.lastPathComponent) }
                try FileManager.default.removeItem(at: url)
                if url.lastPathComponent == "a.bin" {
                    try FileManager.default.moveItem(at: cache, to: relocated)
                    try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: victim)
                }
            }
        }
        #expect(trashedNames.value == ["a.bin"])
        #expect(FileManager.default.fileExists(atPath: victim.appending(path: "b.bin").path))
        #expect(FileManager.default.fileExists(atPath: victim.appending(path: "keep.txt").path))
    }

    // MARK: - Helpers

    private func fileIdentity(of url: URL) throws -> FileIdentity {
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }
}
