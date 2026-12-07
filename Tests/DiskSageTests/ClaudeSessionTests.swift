import Darwin
import Foundation
import Testing
@testable import DiskSage

struct ClaudeSessionTests {
    /// A fake project under the real `/private/tmp/claude-<uid>` root, removed after each test.
    private func fixture() throws -> TemporaryBuildFixture {
        try TemporaryBuildFixture(base: TemporaryBuildOutput.claudeRoot.appending(path: "DS-session-test-\(UUID())"))
    }

    @Test func sessionFolderIsFoundFromAnyPathInside() {
        let root = TemporaryBuildOutput.claudeRoot.path
        let session = ClaudeSessionActivity.session(containing: URL(fileURLWithPath: "\(root)/project/abc/scratchpad/dd/Build"))
        #expect(session?.path == "\(root)/project/abc")
        #expect(ClaudeSessionActivity.session(containing: URL(fileURLWithPath: "\(root)/lane-dd")) == nil)
        #expect(ClaudeSessionActivity.session(containing: URL(fileURLWithPath: "/private/tmp/other/a/b")) == nil)
    }

    @Test func recentOrUsedSessionIsLive() throws {
        let f = try fixture(); defer { f.remove() }
        let session = try f.folder("abc")
        try f.write("abc/scratchpad/notes.md")
        #expect(ClaudeSessionActivity.isLive(session, activity: .idle, now: f.later(hours: 1)))
        #expect(!ClaudeSessionActivity.isLive(session, activity: .idle, now: f.later(hours: 25)))
        let used = CleanupActivity(paths: [session.appending(path: "tasks/run.output").path])
        #expect(ClaudeSessionActivity.isLive(session, activity: used, now: f.later(hours: 25)))
    }

    @Test func scratchpadIsOfferedOnlyForReviewAfterThreeDays() throws {
        let f = try fixture(); defer { f.remove() }
        try f.write("abc/scratchpad/result.json")
        let scratchpad = CleanupPath.fileURL(f.base.appending(path: "abc/scratchpad"))
        #expect(TemporaryBuildOutput.kind(of: scratchpad) == .scratchpad)
        #expect(ClaudeSessionActivity.scratchpads().contains(scratchpad))
        #expect(TemporaryBuildInspector.inspect(scratchpad, activity: .idle, now: f.later(hours: 48)) == nil)
        let target = try #require(TemporaryBuildInspector.inspect(scratchpad, activity: .idle, now: f.later(hours: 80)))
        #expect(target.risk == .medium && target.deletionMode == .item)
        try f.write("abc/scratchpad/clone/.git/HEAD")
        #expect(TemporaryBuildInspector.inspect(scratchpad, activity: .idle, now: f.later(hours: 80)) == nil)
    }

    @Test func liveSessionKeepsEvenCompiledFiles() throws {
        let f = try fixture(); defer { f.remove() }
        let derived = try f.derivedData("abc/scratchpad/dd")
        let live = TemporaryBuildInspector.scan(discovered: [derived], activity: .idle, now: f.later(hours: 2), extraFolders: { [] })
        #expect(live.candidates.isEmpty && live.generatedRoots.isEmpty)
        let scratchpad = CleanupPath.fileURL(f.base.appending(path: "abc/scratchpad"))
        let stale = TemporaryBuildInspector.scan(discovered: [derived], activity: .idle, now: f.later(hours: 30),
            extraFolders: { [scratchpad] })
        // After a day the build folder can go automatically; the scratchpad still waits for three days.
        #expect(stale.candidates.map(\.url) == [derived])
        #expect(stale.candidates.first?.risk == .low)
        let target = try #require(stale.candidates.first)
        try TemporaryBuildInspector.verifyBeforeDeletion(target, activity: .idle, now: f.later(hours: 30))
        // A session that is live again at deletion time blocks the deletion.
        #expect(throws: FeatureFailure.self) {
            try TemporaryBuildInspector.verifyBeforeDeletion(target, activity: .idle, now: f.later(hours: 2))
        }
    }

    @Test func staleScratchpadCoversTheBuildFoldersInside() throws {
        let f = try fixture(); defer { f.remove() }
        let derived = try f.derivedData("abc/scratchpad/dd")
        let generated = try f.folder("abc/scratchpad/tool/.build")
        let scratchpad = CleanupPath.fileURL(f.base.appending(path: "abc/scratchpad"))
        let result = TemporaryBuildInspector.scan(discovered: [derived, generated], activity: .idle,
            now: f.later(hours: 80), extraFolders: { [scratchpad] })
        #expect(result.candidates.map(\.url) == [scratchpad])
        #expect(result.generatedRoots.isEmpty)
    }

    private func setModificationDate(_ date: Date, at url: URL) throws {
        let interval = date.timeIntervalSince1970
        let sec = Int(interval)
        let nsec = Int((interval - Double(sec)) * 1_000_000_000)
        var times = (timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: sec, tv_nsec: nsec))
        let result = withUnsafePointer(to: &times) { ptr in
            ptr.withMemoryRebound(to: timespec.self, capacity: 2) {
                utimensat(AT_FDCWD, url.path, $0, AT_SYMLINK_NOFOLLOW)
            }
        }
        guard result == 0 else {
            throw FeatureFailure(message: "utimensat failed: \(String(cString: strerror(errno)))")
        }
    }

    private func swiftPMBuildFolder(_ f: TemporaryBuildFixture, relative: String) throws -> URL {
        _ = try f.folder("\(relative)/repositories")
        try f.write("\(relative)/workspace-state.json", bytes: 64)
        try f.write("\(relative)/debug/a.o", bytes: 4_096)
        return CleanupPath.fileURL(f.base.appending(path: relative))
    }

    @Test func batchDeletesSiblingBuildFoldersInOneIdleSessionWithoutSelfPoisoning() async throws {
        let f = try fixture(); defer { f.remove() }
        let logRoot = TemporaryBuildOutput.temporaryRoot.appending(path: "DS-claude-logs-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: logRoot) }
        try FileManager.default.createDirectory(at: logRoot, withIntermediateDirectories: true)

        let b1 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj1/.build")
        let b2 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj2/.build")
        let b3 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj3/.build")
        let batchNow = f.later(hours: 30)

        let scan = TemporaryBuildInspector.scan(discovered: [b1, b2, b3], activity: .idle, now: batchNow, extraFolders: { [] })
        #expect(scan.candidates.count == 3)

        let logger = CleanupLogger(directory: logRoot)
        let service = CleanupService(
            logger: logger,
            now: { batchNow },
            activity: { .idle },
            writeEvent: { event in
                try logger.append(event)
                // Simulate macOS updating the deleted item's parent directory timestamp during batch execution.
                if event.event == .itemFinished, event.succeeded == true, let rawPath = event.path {
                    let parent = URL(fileURLWithPath: rawPath).deletingLastPathComponent()
                    try? setModificationDate(batchNow, at: parent)
                }
            }
        )
        let report = await service.delete(scan.candidates, trigger: .automatic)
        #expect(report.failures.isEmpty)
        #expect(report.items.count == 3)
        #expect(report.items.allSatisfy { $0.succeeded })
        #expect(!f.exists(b1) && !f.exists(b2) && !f.exists(b3))
    }

    @Test func newFileInTasksOrPreviouslyCleanedParentStillBlocksSubsequentSessionItems() async throws {
        // Case A: A new file in `tasks/run.output` after item 1 finishes blocks item 2.
        do {
            let f = try fixture(); defer { f.remove() }
            let logRoot = TemporaryBuildOutput.temporaryRoot.appending(path: "DS-claude-logs-\(UUID())", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: logRoot) }
            try FileManager.default.createDirectory(at: logRoot, withIntermediateDirectories: true)

            let b1 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj1/.build")
            let b2 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj2/.build")
            let batchNow = f.later(hours: 30)
            let scan = TemporaryBuildInspector.scan(discovered: [b1, b2], activity: .idle, now: batchNow, extraFolders: { [] })
            #expect(scan.candidates.count == 2)

            let logger = CleanupLogger(directory: logRoot)
            let service = CleanupService(
                logger: logger,
                now: { batchNow },
                activity: { .idle },
                writeEvent: { event in
                    try logger.append(event)
                    if event.event == .itemFinished, event.succeeded == true, event.path == b1.path {
                        let taskOutput = try f.write("sess/tasks/run.output", bytes: 64)
                        try setModificationDate(batchNow, at: taskOutput)
                    }
                }
            )
            let report = await service.delete(scan.candidates, trigger: .automatic)
            #expect(report.items.count == 2)
            #expect(report.items[0].succeeded)
            #expect(!report.items[1].succeeded)
            #expect(report.items[1].errorDescription == "A Claude session still uses this folder. Nothing was deleted.")
            #expect(f.exists(b2))
        }

        // Case B: A new file written inside the previously cleaned parent (`scratchpad/proj1/new.txt`) still blocks item 2.
        do {
            let f = try fixture(); defer { f.remove() }
            let logRoot = TemporaryBuildOutput.temporaryRoot.appending(path: "DS-claude-logs-\(UUID())", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: logRoot) }
            try FileManager.default.createDirectory(at: logRoot, withIntermediateDirectories: true)

            let b1 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj1/.build")
            let b2 = try swiftPMBuildFolder(f, relative: "sess/scratchpad/proj2/.build")
            let batchNow = f.later(hours: 30)
            let scan = TemporaryBuildInspector.scan(discovered: [b1, b2], activity: .idle, now: batchNow, extraFolders: { [] })
            #expect(scan.candidates.count == 2)

            let logger = CleanupLogger(directory: logRoot)
            let service = CleanupService(
                logger: logger,
                now: { batchNow },
                activity: { .idle },
                writeEvent: { event in
                    try logger.append(event)
                    if event.event == .itemFinished, event.succeeded == true, event.path == b1.path {
                        let newFile = try f.write("sess/scratchpad/proj1/new.txt", bytes: 64)
                        try setModificationDate(batchNow, at: newFile)
                    }
                }
            )
            let report = await service.delete(scan.candidates, trigger: .automatic)
            #expect(report.items.count == 2)
            #expect(report.items[0].succeeded)
            #expect(!report.items[1].succeeded)
            #expect(report.items[1].errorDescription == "A Claude session still uses this folder. Nothing was deleted.")
            #expect(f.exists(b2))
        }
    }
}
