import Foundation
import Testing
@testable import DiskSage

struct SwiftPMCheckoutGuardTests {
    private let hash = "fsimadikzvgqalcrcjftffgsluzr"

    private func writeInfoPlist(at folder: URL, workspacePath: String) throws {
        let plist: [String: Any] = ["WorkspacePath": workspacePath]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appending(path: "info.plist"))
    }

    @Test func orphanedDerivedDataWorkspaceIsOfferedAtLowRisk() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let missingWorkspace = f.base.appending(path: "DeletedApp/App.xcodeproj").path
        let folder = f.base.appending(path: "Library/Developer/Xcode/DerivedData/DeletedApp-\(hash)")
        try writeInfoPlist(at: folder, workspacePath: missingWorkspace)
        try f.write("Library/Developer/Xcode/DerivedData/DeletedApp-\(hash)/Build/Intermediates.noindex/a.o")

        #expect(XcodeWorkspaceStatus.check(derivedDataFolder: folder) == .missing(missingWorkspace))
        // After 2 hours idle, an orphaned workspace is already low risk (active workspaces require 3 days).
        let candidate = try #require(TemporaryBuildInspector.inspect(folder, activity: .idle, now: f.later(hours: 2), home: f.base))
        #expect(candidate.risk == .low)
        #expect(candidate.reason.contains("workspace no longer exists"))

        // If the workspace reappears before deletion, pre-deletion verification refuses it.
        _ = try f.folder("DeletedApp/App.xcodeproj")
        #expect(XcodeWorkspaceStatus.check(derivedDataFolder: folder) == .present(missingWorkspace))
        #expect(throws: (any Error).self) {
            try TemporaryBuildInspector.verifyBeforeDeletion(candidate, activity: .idle, now: f.later(hours: 2), home: f.base)
        }
    }

    @Test func unmountedExternalVolumeIsNotTreatedAsOrphaned() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let folder = f.base.appending(path: "Library/Developer/Xcode/DerivedData/ExternalApp-\(hash)")
        try writeInfoPlist(at: folder, workspacePath: "/Volumes/DiskSageMissingVolume-\(UUID().uuidString)/App.xcodeproj")
        try f.write("Library/Developer/Xcode/DerivedData/ExternalApp-\(hash)/Build/a.o")

        #expect(XcodeWorkspaceStatus.check(derivedDataFolder: folder) == .unknown)
        // Not orphaned: stays excluded at 2 hours idle.
        #expect(TemporaryBuildInspector.inspect(folder, activity: .idle, now: f.later(hours: 2), home: f.base) == nil)
    }

    @Test func dirtyOrLocalCommitSwiftPMCheckoutRefusesWholeFolderDeletion() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let derived = try f.derivedData("app-derived")
        let (_, checkout) = try f.swiftPMClone(in: "app-derived/SourcePackages", name: "dep")

        // Clean clone passes both scan and pre-deletion checks.
        let clean = try #require(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home))
        try TemporaryBuildInspector.verifyBeforeDeletion(clean, activity: .idle, now: f.later(hours: 30), home: f.home)

        // Uncommitted edit inside the dependency checkout blocks both scan and pre-deletion.
        try Data("edited\n".utf8).write(to: checkout.appending(path: "Package.swift"))
        #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
        #expect(throws: (any Error).self) {
            try TemporaryBuildInspector.verifyBeforeDeletion(clean, activity: .idle, now: f.later(hours: 30), home: f.home)
        }

        // Committing locally (not on origin) still blocks deletion.
        let git = WorktreeGitProcess()
        _ = try git.run(checkout.path, ["config", "user.name", "Test"])
        _ = try git.run(checkout.path, ["config", "user.email", "test@example.com"])
        _ = try git.run(checkout.path, ["add", "Package.swift"])
        _ = try git.run(checkout.path, ["commit", "-m", "Local work"])
        #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
    }

    @Test func stashedSwiftPMCheckoutAndLinkedGitDirAreRefused() throws {
        let f = try TemporaryBuildFixture(); defer { f.remove() }
        let derived = try f.derivedData("stash-derived")
        let (_, checkout) = try f.swiftPMClone(in: "stash-derived/SourcePackages", name: "dep")
        let git = WorktreeGitProcess()
        _ = try git.run(checkout.path, ["config", "user.name", "Test"])
        _ = try git.run(checkout.path, ["config", "user.email", "test@example.com"])
        try Data("wip\n".utf8).write(to: checkout.appending(path: "Package.swift"))
        _ = try git.run(checkout.path, ["stash", "push", "-m", "wip"])
        #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)

        // FolderSurvey detects linked-worktree gitdirs (HEAD beside commondir) even without objects/.
        let linkedDir = try f.folder("linked-holder")
        try f.write("linked-holder/meta/HEAD")
        try f.write("linked-holder/meta/commondir")
        #expect(throws: (any Error).self) { try FolderSurvey.read(linkedDir, gitAllowedUnder: []) }
    }

    private func swiftPMCloneIgnoring(_ gitignore: String, in container: String, fixture f: TemporaryBuildFixture) throws -> (mirror: URL, checkout: URL) {
        let git = WorktreeGitProcess()
        let upstream = try f.folder(".upstream-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: upstream) }
        _ = try git.run(upstream.path, ["init", "-b", "main"])
        _ = try git.run(upstream.path, ["config", "user.name", "Test"])
        _ = try git.run(upstream.path, ["config", "user.email", "test@example.com"])
        try Data("public let x = 1\n".utf8).write(to: upstream.appending(path: "Package.swift"))
        try Data(gitignore.utf8).write(to: upstream.appending(path: ".gitignore"))
        _ = try git.run(upstream.path, ["add", "Package.swift", ".gitignore"])
        _ = try git.run(upstream.path, ["commit", "-m", "Initial"])

        let reposDir = try f.folder("\(container)/repositories")
        let checkoutsDir = try f.folder("\(container)/checkouts")
        let mirror = CleanupPath.fileURL(reposDir.appending(path: "dep-1"))
        let checkout = CleanupPath.fileURL(checkoutsDir.appending(path: "dep"))
        _ = try git.run(reposDir.path, ["clone", "--mirror", upstream.path, mirror.path])
        _ = try git.run(checkoutsDir.path, ["clone", mirror.path, checkout.path])
        return (mirror, checkout)
    }

    @Test func xcodeGeneratedSwiftPMMetadataAllowsCleanupForIgnoredAndUntrackedFiles() throws {
        // Untracked `.swiftpm/xcode/` metadata and `.DS_Store` (no `.gitignore`).
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("Library/Developer/Xcode/DerivedData/Untracked-\(hash)")
            _ = try f.swiftPMClone(in: "Library/Developer/Xcode/DerivedData/Untracked-\(hash)/SourcePackages", name: "dep")

            let baseRel = "Library/Developer/Xcode/DerivedData/Untracked-\(hash)/SourcePackages/checkouts/dep"
            try f.write("\(baseRel)/.swiftpm/xcode/package.xcworkspace/contents.xcworkspacedata", bytes: 64)
            try f.write("\(baseRel)/.swiftpm/xcode/xcshareddata/xcschemes/Pkg.xcscheme", bytes: 64)
            try f.write("\(baseRel)/.swiftpm/xcode/xcuserdata/user.xcuserdatad/UserInterfaceState.xcuserstate", bytes: 64)
            try f.write("\(baseRel)/.DS_Store", bytes: 32)

            let candidate = try #require(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.base))
            try TemporaryBuildInspector.verifyBeforeDeletion(candidate, activity: .idle, now: f.later(hours: 30), home: f.base)
        }

        // Gitignored `.swiftpm/` and `.DS_Store` (`git status` emits `!! .swiftpm/`).
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("Library/Developer/Xcode/DerivedData/Ignored-\(hash)")
            _ = try swiftPMCloneIgnoring(".swiftpm/\n.DS_Store\n", in: "Library/Developer/Xcode/DerivedData/Ignored-\(hash)/SourcePackages", fixture: f)

            let baseRel = "Library/Developer/Xcode/DerivedData/Ignored-\(hash)/SourcePackages/checkouts/dep"
            try f.write("\(baseRel)/.swiftpm/xcode/package.xcworkspace/contents.xcworkspacedata", bytes: 64)
            try f.write("\(baseRel)/.swiftpm/xcode/xcshareddata/xcschemes/Pkg.xcscheme", bytes: 64)
            try f.write("\(baseRel)/.swiftpm/xcode/xcuserdata/user.xcuserdatad/UserInterfaceState.xcuserstate", bytes: 64)
            try f.write("\(baseRel)/.DS_Store", bytes: 32)

            let candidate = try #require(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.base))
            try TemporaryBuildInspector.verifyBeforeDeletion(candidate, activity: .idle, now: f.later(hours: 30), home: f.base)
        }
    }

    @Test func unexpectedFilesOrSymlinksInsideSwiftPMOrIgnoredRootFilesStillRefuse() throws {
        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("unexpected-txt")
            let (_, checkout) = try swiftPMCloneIgnoring(".swiftpm/\n", in: "unexpected-txt/SourcePackages", fixture: f)
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) != nil)

            let notes = checkout.appending(path: ".swiftpm/notes.txt")
            try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("important".utf8).write(to: notes)
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
        }

        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("unexpected-xcode-env")
            let (_, checkout) = try f.swiftPMClone(in: "unexpected-xcode-env/SourcePackages", name: "dep")
            let secret = checkout.appending(path: ".swiftpm/xcode/secret.env")
            try FileManager.default.createDirectory(at: secret.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("KEY=VAL".utf8).write(to: secret)
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
        }

        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("symlink-xcode")
            let (_, checkout) = try f.swiftPMClone(in: "symlink-xcode/SourcePackages", name: "dep")
            let outside = try f.folder("outside-target")
            let xcodeDir = checkout.appending(path: ".swiftpm/xcode", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: xcodeDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: xcodeDir.appending(path: "link"), withDestinationURL: outside)
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
        }

        do {
            let f = try TemporaryBuildFixture(); defer { f.remove() }
            let derived = try f.derivedData("ignored-env-root")
            let (_, checkout) = try swiftPMCloneIgnoring(".env\n", in: "ignored-env-root/SourcePackages", fixture: f)
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) != nil)

            try Data("SECRET=1".utf8).write(to: checkout.appending(path: ".env"))
            #expect(TemporaryBuildInspector.inspect(derived, activity: .idle, now: f.later(hours: 30), home: f.home) == nil)
        }
    }
}
