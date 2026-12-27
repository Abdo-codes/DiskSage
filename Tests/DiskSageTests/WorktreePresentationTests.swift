import AppKit
import ComposableArchitecture
import SwiftUI
import Testing
@testable import DiskSage

@MainActor
struct WorktreePresentationTests {
    @Test func initialConfirmationExposesMixedLossBeforeAcknowledgement() throws {
        var item = WorktreesFeatureTests.item()
        item.modified = ["Sources/Local edits.swift"]
        item.untracked = ["Notes/"]
        item.ignored = ["Config/"]
        item.ignoredFiles = [.init(path: "Config/.env", estimatedBytes: 146, symbolicLink: false),
            .init(path: "Config/private.json", estimatedBytes: 192, symbolicLink: false)]
        item.estimatedBytes = 2_500_000
        item.removalWarnings = ["Uncommitted files will be permanently deleted."]
        item.cleanupConcerns = WorktreeValuePolicy.concerns(item, ignored: Set(item.ignored), metadataDisposable: true, retained: true, draft: false)
        let original = try confirmation(item, name: "worktree-mixed")
        #expect(try confirmation(item) == original)
        var changed = item
        changed.modified = ["Sources/Other edits.swift"]
        #expect(try confirmation(changed) != original)
        var ignored = item
        ignored.ignoredFiles?[1].path = "Config/another.json"
        #expect(try confirmation(ignored) != original)
    }

    @Test func largeInventoriesExposePrivateFilesAndTotalIgnoredCount() throws {
        var item = WorktreesFeatureTests.item()
        item.estimatedBytes = 18_000_000
        item.cleanupConcerns = ["Local settings or ignored files outside generated caches will be lost."]
        item.ignoredFiles = (0..<149_999).map { .init(path: ".build/\($0)", estimatedBytes: 120, symbolicLink: false) }
        item.ignoredFiles?.append(.init(path: ".env", estimatedBytes: 120, symbolicLink: false))
        let original = try confirmation(item, name: "worktree-large")
        var changed = item
        changed.ignoredFiles?[149_999].path = ".key"
        #expect(try confirmation(changed) != original)
        // Only the count changes in the first screenful when a distant cache entry is removed.
        item.ignoredFiles?.remove(at: 149_998)
        #expect(try confirmation(item) != original)
    }

    @Test func generatedFilesDoNotBuryTheNextWorktree() throws {
        var first = WorktreesFeatureTests.item()
        first.estimatedBytes = 120_120
        first.ignoredFiles = (0..<1_000).map { .init(path: ".build/\($0)", estimatedBytes: 120, symbolicLink: false) }
        first.ignoredFiles?.append(.init(path: ".env", estimatedBytes: 120, symbolicLink: false))
        func review(_ path: String, name: String? = nil) throws -> Data {
            var second = WorktreesFeatureTests.item()
            second.worktree.path = "/fixture/second"
            second.estimatedBytes = 120
            second.ignoredFiles = [.init(path: path, estimatedBytes: 120, symbolicLink: false)]
            let view = WorktreeConfirmationView(preview: WorktreePreview(items: [first, second]), confirm: { _, _ in }, dismiss: {})
            return try render(view, size: NSSize(width: 660, height: 610), name: name)
        }
        let original = try review("Config/.env", name: "worktree-multiple")
        #expect(try review("Config/.key") != original)
    }

    @Test func folderOnlyEvidenceStillShowsThePathAndPrivateGitWarning() throws {
        var item = WorktreesFeatureTests.item()
        item.estimatedBytes = 250_000
        item.ignored = ["Private/"]
        item.removalWarnings = ["Nested Git repository data will be deleted: Nested/.git."]
        let original = try confirmation(item, name: "worktree-folder")
        var ignored = item
        ignored.ignored = ["Secrets/"]
        #expect(try confirmation(ignored) != original)
        item.removalWarnings = ["Nested Git repository data will be deleted: Second/.git."]
        #expect(try confirmation(item) != original)
    }

    @Test func approvalActionsIdentifyTheActualPermission() async throws {
        var actions: [Data] = []
        let size = NSSize(width: 600, height: 440)
        for schedule in [true, false] {
            var state = ManagementTestSupport.initial()
            state.candidates = [FeatureTestSupport.candidate()]
            let store = ManagementTestSupport.store(state) {
                $0.diskSage.preferences = { CleanupPreferences(agentPolicy: .automaticLowRisk) }
                $0.management.settings = { ToolSettings.entries.mapValues(\.fallback) }
                $0.date = .constant(Date(timeIntervalSince1970: 1_798_500_000))
            }
            var args = ManagementTestSupport.createArguments
            args["scope"] = "folderContents"
            let request = try ManagementTestSupport.request(schedule ? "create_schedule" : "request_advice",
                schedule ? args : ["provider": "claude"])
            await store.send(.agentToolRequest(request)).finish()
            let approval = try #require(store.pendingManagementApproval)
            let view = ManagementApprovalView(request: approval, approve: {}, reject: {})
            try render(view, size: size, name: schedule ? "schedule" : "advisor")
            // Hold the title and details constant to isolate the permission shown in the action row.
            let sameCopy = ManagementApproval(id: approval.id, request: request, title: "Permission", details: "Review",
                schedule: approval.schedule, configuration: approval.configuration)
            actions.append(try render(ManagementApprovalView(request: sameCopy, approve: {}, reject: {}), size: size))
        }
        #expect(actions[0] != actions[1])
    }

    @Test func reviewAndConfirmationRenderOffscreen() throws {
        var clean = WorktreesFeatureTests.item()
        clean.worktree.path = "/Users/developer/Projects/Example-feature"
        clean.worktree.commonDirectory = "/Users/developer/Projects/Example/.git"
        clean.worktree.head = String(repeating: "a", count: 40)
        clean.retainedRefs = ["refs/heads/feature": clean.worktree.head]
        clean.estimatedBytes = 1_500_000_000
        clean.localCommits = [clean.worktree.head + " Add feature"]
        clean.ignored = [".build/", ".env"]
        clean.ignoredFiles = [.init(path: ".build/output", estimatedBytes: 1000, symbolicLink: false),
            .init(path: ".env", estimatedBytes: 4096, symbolicLink: false)]
        clean.activity = "No matching process observed; editor and agent activity is unknown."
        var disposable = clean
        disposable.cleanupConcerns = []
        disposable.ignored = [".build/"]
        disposable.ignoredFiles = [.init(path: ".build/output", estimatedBytes: 1000, symbolicLink: false)]
        disposable.untracked = [".build-dd/"]
        disposable.removalWarnings = ["Generated caches and anchored Claude markers are included."]
        try render(WorktreeConfirmationView(preview: WorktreePreview(items: [disposable]), confirm: { _, _ in }, dismiss: {}),
            size: NSSize(width: 708, height: 620), name: "worktree-simple-confirmation")
        var blocked = clean
        blocked.worktree.path = "/Users/developer/Projects/Example-work-in-progress"
        blocked.worktree.branch = "refs/heads/work-in-progress"
        blocked.modified = ["Sources/An important file.swift"]
        blocked.blockers = ["Preserve modified files before removal."]
        var state = AppFeature.State()
        state.worktrees.items = [clean, blocked]; state.worktrees.loaded = true
        state.worktrees.configuration.roots = ["/Users/developer/Projects"]
        let model = AppModel(store: ManagementTestSupport.store(state))
        try render(WorktreeReviewView(model: model), size: NSSize(width: 1100, height: 720), name: "worktree-review")
        state.worktrees.activeRemoval = WorktreePreview(items: [disposable])
        state.worktrees.removing = true
        let running = AppModel(store: ManagementTestSupport.store(state))
        #expect(running.worktrees.pending == nil)
        try render(WorktreeReviewView(model: running), size: NSSize(width: 1100, height: 720), name: "worktree-background-removal")
        try render(WorktreeDetailView(item: clean, protected: false, busy: false, integration: "refs/heads/main", setIntegration: { _ in }, protect: { _ in }),
            size: NSSize(width: 620, height: 760), name: "worktree-detail")
        try render(WorktreeConfirmationView(preview: WorktreePreview(items: [clean]), confirm: { _, _ in }, dismiss: {}),
            size: NSSize(width: 708, height: 700), name: "worktree-confirmation")
        var discard = clean
        discard.modified = ["Sources/Local edits.swift"]
        discard.untracked = [".build-dd/"]
        discard.removalWarnings = ["Uncommitted files will be permanently deleted.", "Private Git metadata will be deleted: CLAUDE_BASE.",
            "Nested Git repository data will be deleted: .build-dd/SourcePackages/checkouts/dependency/.git."]
        try render(WorktreeConfirmationView(preview: WorktreePreview(items: [discard]), confirm: { _, _ in }, dismiss: {}),
            size: NSSize(width: 708, height: 760), name: "worktree-discard-confirmation")
    }

    private func confirmation(_ item: WorktreeInspection, name: String? = nil) throws -> Data {
        let view = WorktreeConfirmationView(preview: WorktreePreview(items: [item]), confirm: { _, _ in }, dismiss: {})
        return try render(view, size: NSSize(width: 660, height: 610), name: name)
    }

    @discardableResult
    private func render<V: View>(_ view: V, size: NSSize, name: String? = nil) throws -> Data {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .dark).background(Color(nsColor: .windowBackgroundColor)))
        hosting.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        hosting.setFrameSize(size)
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
        #expect(!window.isVisible)
        let pixels = try #require(bitmap.representation(using: .png, properties: [:]))
        if let name, let path = ProcessInfo.processInfo.environment["DISKSAGE_WORKTREE_PREVIEW_DIRECTORY"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try pixels.write(to: folder.appending(path: name + ".png"))
        }
        return pixels
    }
}
