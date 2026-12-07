import Darwin
import Foundation
import Testing
@testable import DiskSage

struct BazelOutputBaseTests {
    private let baseHexA = "0123456789abcdef0123456789abcdef"
    private let baseHexB = "fedcba9876543210fedcba9876543210"

    @Test func workspaceStatusDetectsPresentMissingAndUnknown() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let repo = try f.folder("repos/live-workspace")
        let bazelRoot = try f.folder("_bazel_test")

        let presentBase = try f.folder("_bazel_test/\(baseHexA)")
        try Data("WORKSPACE: \(repo.path)\n\nNotes\n".utf8).write(to: presentBase.appending(path: "README"))
        #expect(BazelWorkspaceStatus.check(outputBase: presentBase) == .present(repo.path))
        #expect(!BazelWorkspaceStatus.check(outputBase: presentBase).isMissing)

        let missingPath = f.base.appending(path: "repos/deleted-workspace").path
        let missingBase = try f.folder("_bazel_test/\(baseHexB)")
        try Data("WORKSPACE: \(missingPath)\r\n".utf8).write(to: missingBase.appending(path: "README"))
        #expect(BazelWorkspaceStatus.check(outputBase: missingBase) == .missing(missingPath))
        #expect(BazelWorkspaceStatus.check(outputBase: missingBase).isMissing)

        // Missing, malformed, symlinked README, or unmounted /Volumes path must be .unknown.
        let emptyBase = try f.folder("_bazel_test/no-readme")
        #expect(BazelWorkspaceStatus.check(outputBase: emptyBase) == .unknown)

        let badBase = try f.folder("_bazel_test/bad-readme")
        try Data("NOT_WORKSPACE: /tmp/x\n".utf8).write(to: badBase.appending(path: "README"))
        #expect(BazelWorkspaceStatus.check(outputBase: badBase) == .unknown)

        let linkBase = try f.folder("_bazel_test/symlink-readme")
        try FileManager.default.createSymbolicLink(at: linkBase.appending(path: "README"),
                                                 withDestinationURL: missingBase.appending(path: "README"))
        #expect(BazelWorkspaceStatus.check(outputBase: linkBase) == .unknown)

        let unmountedBase = try f.folder("_bazel_test/unmounted-vol")
        try Data("WORKSPACE: /Volumes/DiskSageMissingDrive-\(UUID())/repo\n".utf8)
            .write(to: unmountedBase.appending(path: "README"))
        #expect(BazelWorkspaceStatus.check(outputBase: unmountedBase) == .unknown)
        _ = bazelRoot
    }

    @Test func serverPIDCheckDetectsLiveDeadAndCorruptPIDFiles() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let base = try f.folder("_bazel_test/\(baseHexA)")
        #expect(!BazelWorkspaceStatus.isServerRunning(outputBase: base))
        #expect(!BazelWorkspaceStatus.hasServerPIDFile(outputBase: base))

        _ = try f.folder("_bazel_test/\(baseHexA)/server")
        let pidURL = base.appending(path: "server/server.pid.txt")

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "while :; do sleep 0.2; done"]
        try child.run()
        try Data("\(child.processIdentifier)\n".utf8).write(to: pidURL)
        #expect(BazelWorkspaceStatus.isServerRunning(outputBase: base))
        #expect(BazelWorkspaceStatus.hasServerPIDFile(outputBase: base))

        child.terminate()
        child.waitUntilExit()
        #expect(!BazelWorkspaceStatus.isServerRunning(outputBase: base))
        // PID file still present even after process exits -> hasServerPIDFile stays conservative.
        #expect(BazelWorkspaceStatus.hasServerPIDFile(outputBase: base))

        // Corrupt PID file fails closed.
        try Data("not-a-pid".utf8).write(to: pidURL)
        #expect(BazelWorkspaceStatus.isServerRunning(outputBase: base))
        #expect(BazelWorkspaceStatus.hasServerPIDFile(outputBase: base))
    }

    @Test func kindAndRiskSupportSymlinkedExecrootGitOrphanFastPathAndServerGuard() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let bazelRoot = try f.folder("_bazel_test")
        #expect(TemporaryBuildOutput.isBazelOutputBaseFolderName(baseHexA))
        #expect(!TemporaryBuildOutput.isBazelOutputBaseFolderName("cache"))
        #expect(!TemporaryBuildOutput.isBazelOutputBaseFolderName("install"))
        #expect(!TemporaryBuildOutput.isBazelOutputBaseFolderName(baseHexA.uppercased()))

        // Missing DO_NOT_BUILD_HERE or wrong name is ignored.
        _ = try f.folder("_bazel_test/cache")
        let noMarker = try f.folder("_bazel_test/\(baseHexA)")
        #expect(TemporaryBuildOutput.kind(of: f.base.appending(path: "_bazel_test/cache"), home: f.home, bazelRoot: bazelRoot) == nil)
        #expect(TemporaryBuildOutput.kind(of: noMarker, home: f.home, bazelRoot: bazelRoot) == nil)

        // Real workspace repo with real .git dir outside output base, symlinked into execroot/_main/.git.
        let repo = try f.folder("repos/active")
        let realGitMarker = try f.folder("repos/active/.git")
        try Data("ref: refs/heads/main\n".utf8).write(to: realGitMarker.appending(path: "HEAD"))

        let activeBase = noMarker
        try f.write("_bazel_test/\(baseHexA)/DO_NOT_BUILD_HERE", bytes: 64)
        try Data("WORKSPACE: \(repo.path)\n".utf8).write(to: activeBase.appending(path: "README"))
        try f.write("_bazel_test/\(baseHexA)/bazel-out/darwin/bin/lib.o", bytes: 8_192)
        let execMain = try f.folder("_bazel_test/\(baseHexA)/execroot/_main")
        try FileManager.default.createSymbolicLink(at: execMain.appending(path: ".git"), withDestinationURL: realGitMarker)

        #expect(TemporaryBuildOutput.kind(of: activeBase, home: f.home, bazelRoot: bazelRoot) == .bazelOutputBase)
        #expect(TemporaryBuildInspector.inspect(activeBase, activity: .idle, now: f.later(hours: 12), home: f.home, bazelRoot: bazelRoot) == nil)
        let medium = try #require(TemporaryBuildInspector.inspect(activeBase, activity: .idle, now: f.later(hours: 30), home: f.home, bazelRoot: bazelRoot))
        #expect(medium.risk == .medium && medium.category == .build)
        let low = try #require(TemporaryBuildInspector.inspect(activeBase, activity: .idle, now: f.later(hours: 80), home: f.home, bazelRoot: bazelRoot))
        #expect(low.risk == .low)

        // Real .git directory under execroot, symlinked .git outside execroot, and bare HEAD are still refused.
        try f.write("_bazel_test/\(baseHexA)/execroot/_nested/.git/HEAD", bytes: 32)
        #expect(throws: FeatureFailure.self) {
            try FolderSurvey.read(activeBase, gitAllowedUnder: [], allowSymlinkedGitUnder: ["execroot"])
        }
        try FileManager.default.removeItem(at: activeBase.appending(path: "execroot/_nested"))

        let extRepo = try f.folder("_bazel_test/\(baseHexA)/external/some_repo")
        try FileManager.default.createSymbolicLink(at: extRepo.appending(path: ".git"), withDestinationURL: realGitMarker)
        #expect(throws: FeatureFailure.self) {
            try FolderSurvey.read(activeBase, gitAllowedUnder: [], allowSymlinkedGitUnder: ["execroot"])
        }
        try FileManager.default.removeItem(at: extRepo.appending(path: ".git"))

        try f.write("_bazel_test/\(baseHexA)/execroot/_bare/HEAD", bytes: 16)
        _ = try f.folder("_bazel_test/\(baseHexA)/execroot/_bare/objects")
        #expect(throws: FeatureFailure.self) {
            try FolderSurvey.read(activeBase, gitAllowedUnder: [], allowSymlinkedGitUnder: ["execroot"])
        }
        try FileManager.default.removeItem(at: activeBase.appending(path: "execroot/_bare"))

        // Orphaned Bazel workspace is offered at .low risk after 2h, unless server is running.
        let orphanBase = try f.folder("_bazel_test/\(baseHexB)")
        try f.write("_bazel_test/\(baseHexB)/DO_NOT_BUILD_HERE", bytes: 64)
        let missingWorkspace = f.base.appending(path: "repos/removed").path
        try Data("WORKSPACE: \(missingWorkspace)\n".utf8).write(to: orphanBase.appending(path: "README"))
        try f.write("_bazel_test/\(baseHexB)/bazel-out/darwin/bin/target.o", bytes: 8_192)
        let orphanExec = try f.folder("_bazel_test/\(baseHexB)/execroot/_main")
        try FileManager.default.createSymbolicLink(at: orphanExec.appending(path: ".git"), withDestinationURL: realGitMarker)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "while :; do sleep 0.2; done"]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        _ = try f.folder("_bazel_test/\(baseHexB)/server")
        let pidURL = orphanBase.appending(path: "server/server.pid.txt")
        try Data("\(child.processIdentifier)\n".utf8).write(to: pidURL)

        #expect(TemporaryBuildInspector.inspect(orphanBase, activity: .idle, now: f.later(hours: 2), home: f.home, bazelRoot: bazelRoot) == nil)
        let liveDiag = PathDiagnostics.explain(orphanBase.path, activity: .idle, now: f.later(hours: 2),
                                               home: f.home, minimumProjectBytes: 1, bazelRoot: bazelRoot)
        #expect(liveDiag.verdict == .skipped)
        #expect(liveDiag.reasons.contains { $0.contains("Bazel server") })

        // VerifyGenerated/verifyBeforeDeletion also rejects if server started after scan.
        try FileManager.default.removeItem(at: pidURL)
        let orphanCandidate = try #require(TemporaryBuildInspector.inspect(orphanBase, activity: .idle, now: f.later(hours: 2), home: f.home, bazelRoot: bazelRoot))
        #expect(orphanCandidate.risk == .low && orphanCandidate.reason.contains("workspace no longer exists"))
        try Data("\(child.processIdentifier)\n".utf8).write(to: pidURL)
        #expect(throws: FeatureFailure.self) {
            try TemporaryBuildInspector.verifyBeforeDeletion(orphanCandidate, activity: .idle, now: f.later(hours: 2), home: f.home, bazelRoot: bazelRoot)
        }

        // Stop server and remove pid file: AgentWorkspaceDiscovery discovers both, policy validates, deletion leaves repo .git intact.
        child.terminate()
        child.waitUntilExit()
        try FileManager.default.removeItem(at: pidURL)
        let discovered = AgentWorkspaceDiscovery.folders(home: f.home, bazelRoot: bazelRoot)
        #expect(Set(discovered) == Set([CleanupPath.fileURL(activeBase), CleanupPath.fileURL(orphanBase)]))
        try SafetyPolicy(home: f.home, now: f.later(hours: 2), bazelRoot: bazelRoot).validate(orphanCandidate)
        try TemporaryBuildInspector.verifyBeforeDeletion(orphanCandidate, activity: .idle, now: f.later(hours: 2), home: f.home, bazelRoot: bazelRoot)
        try SecureFileDeleter.delete(orphanCandidate, entryRemoved: {})
        #expect(!f.exists(orphanBase))
        #expect(f.exists(realGitMarker.appending(path: "HEAD")))

        // Hand-off for per-child generated-file scan: eligible low-risk output base hands off while active-server/recent one stays.
        let cutoff = f.later(hours: 79)
        let handed = try GeneratedFileInventory.read(
            bazelRoot, rule: .buildArtifacts, cutoff: cutoff, activity: .perChild,
            handsOff: GeneratedFileDeleter.wholeFolderRule(activity: .idle, cutoff: cutoff, home: f.home, bazelRoot: bazelRoot)
        )
        #expect(handed.entries.isEmpty)
        let earlierCutoff = f.later(hours: 12)
        let retained = try GeneratedFileInventory.read(
            bazelRoot, rule: .buildArtifacts, cutoff: earlierCutoff, activity: .perChild,
            handsOff: GeneratedFileDeleter.wholeFolderRule(activity: .idle, cutoff: earlierCutoff, home: f.home, bazelRoot: bazelRoot)
        )
        #expect(retained.entries.map(\.path) == ["\(baseHexA)/bazel-out/darwin/bin/lib.o"])
    }
}
