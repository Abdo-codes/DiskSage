import Darwin
import Foundation

/// Turns temporary build output into whole-folder candidates, and checks them again before deletion.
enum TemporaryBuildInspector {
    struct ScanResult {
        var candidates: [CleanupCandidate] = []
        /// Discovered build folders that stay with the generated-file rule.
        var generatedRoots: [URL] = []
    }

    /// Sorts discovered build folders and adds loose bundles and stale scratchpads.
    /// Nothing inside a live Claude session is offered, not even compiled files.
    static func scan(discovered: [URL], activity: CleanupActivity, now: Date = Date(),
                     home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     bazelRoot: URL = TemporaryBuildOutput.bazelRoot(),
                     maxConcurrency: Int = 4,
                     extraFolders: (() -> [URL])? = nil) async -> ScanResult {
        let sessions = ClaudeSessionActivity.Cache(activity: activity, now: now)
        let extra = extraFolders?() ?? (looseBundles() + ClaudeSessionActivity.scratchpads() +
            AgentWorkspaceDiscovery.folders(home: home, bazelRoot: bazelRoot))
        var roots: [URL] = []
        var seen = Set<String>()
        var generated = Set<String>()
        var inspectable = Set<String>()
        for (index, url) in (discovered + extra).enumerated() {
            if Task.isCancelled { return ScanResult() }
            guard !sessions.isInsideLiveSession(url) else { continue }
            let key = CleanupPath.fileURL(url).path
            if seen.insert(key).inserted { roots.append(url) }
            if index < discovered.count { generated.insert(key) }
            if index >= discovered.count ||
                [.derivedData, .swiftPackages].contains(TemporaryBuildOutput.kind(of: url, home: home, bazelRoot: bazelRoot)) {
                inspectable.insert(key)
            }
        }
        let targets = roots.filter { inspectable.contains(CleanupPath.fileURL($0).path) }
        let candidates = await inspectFolders(targets, limit: maxConcurrency) { url in
            inspect(url, activity: activity, now: now, home: home, bazelRoot: bazelRoot)
        }
        guard !Task.isCancelled else { return ScanResult() }
        let offered = Set(candidates.map { CleanupPath.fileURL($0.url).path })
        var result = ScanResult(candidates: candidates, generatedRoots: roots.filter {
            let path = CleanupPath.fileURL($0).path
            return generated.contains(path) && !offered.contains(path)
        })
        // A whole folder already covers everything inside it: offer each file once.
        let wholes = result.candidates.map { CleanupPath.fileURL($0.url).path }
        func covered(_ url: URL) -> Bool {
            let path = CleanupPath.fileURL(url).path
            return wholes.contains { path.hasPrefix($0 + "/") }
        }
        result.candidates.removeAll { covered($0.url) }
        result.generatedRoots.removeAll(where: covered)
        return result
    }

    /// Keep discovery order stable even when a later folder finishes first.
    static func inspectFolders(_ urls: [URL], limit: Int,
                               inspect: @escaping @Sendable (URL) -> CleanupCandidate?) async -> [CleanupCandidate] {
        await withTaskGroup(of: (Int, CleanupCandidate?).self) { group in
            var results = [CleanupCandidate?](repeating: nil, count: urls.count)
            let width = min(4, max(1, limit))
            var completed = 0
            if !urls.isEmpty { await ScanProgress.update?(.builds(completed: 0, total: urls.count)) }
            for index in urls.indices {
                if Task.isCancelled { break }
                if index >= width, let (finished, candidate) = await group.next() {
                    results[finished] = candidate
                    completed += 1
                    await ScanProgress.update?(.builds(completed: completed, total: urls.count))
                }
                _ = group.addTaskUnlessCancelled { (index, Task.isCancelled ? nil : inspect(urls[index])) }
            }
            for await (index, candidate) in group {
                results[index] = candidate
                completed += 1
                await ScanProgress.update?(.builds(completed: completed, total: urls.count))
            }
            return Task.isCancelled ? [] : results.compactMap { $0 }
        }
    }

    /// A whole-folder candidate, or nil when the folder is in use, too new, holds Git data, or fails the policy.
    static func inspect(_ url: URL, activity: CleanupActivity, now: Date = Date(),
                        home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        bazelRoot: URL = TemporaryBuildOutput.bazelRoot(),
                        authorizedRoots: [URL]? = nil) -> CleanupCandidate? {
        let url = CleanupPath.fileURL(url)
        guard let kind = TemporaryBuildOutput.kind(of: url, home: home, bazelRoot: bazelRoot),
              !activity.contains(url), !isLiveBazelServer(url, kind: kind) else { return nil }
        let orphaned = isOrphanedWorkspace(url, kind: kind)
        let survey = try? survey(url, kind: kind) { date in
            risk(kind, FolderSurvey(bytes: 0, newestChange: date), now: now, orphanedWorkspace: orphaned) != nil
        }
        guard let survey, survey.bytes > 0 else { return nil }
        guard let risk = risk(kind, survey, now: now, orphanedWorkspace: orphaned) else { return nil }
        #if !MAC_APP_STORE
        // Only eligible folders need the expensive repository checks. Deletion checks again.
        guard (try? SwiftPMCheckoutGuard.verify(url, kind: kind)) != nil else { return nil }
        #endif
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let name = url.path.hasPrefix(home.path + "/") ? String(url.path.dropFirst(home.path.count + 1)) : url.path
        let candidate = CleanupCandidate(url: url, name: name, category: TemporaryBuildOutput.category(kind),
            size: survey.bytes, risk: risk, reason: reason(kind, survey, now: now, orphanedWorkspace: orphaned),
            identity: FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)), deletionMode: .item)
        guard (try? SafetyPolicy(home: home, now: now, authorizedRoots: authorizedRoots, bazelRoot: bazelRoot).validate(candidate)) != nil else { return nil }
        return candidate
    }

    /// Runs again right before deletion: the kind, the session, the age and the Git check must all still hold.
    static func verifyBeforeDeletion(_ candidate: CleanupCandidate, activity: CleanupActivity, now: Date = Date(),
                                     home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                     bazelRoot: URL = TemporaryBuildOutput.bazelRoot(),
                                     ignoringSessionDirectoryTimestamps: [String: FolderSurvey.DirectoryTimestampSnapshot] = [:]) throws {
        let url = CleanupPath.fileURL(candidate.url)
        guard let kind = TemporaryBuildOutput.kind(of: url, home: home, bazelRoot: bazelRoot) else {
            throw FeatureFailure(message: "The folder no longer looks like build output. Scan again.")
        }
        try activity.requireIdle(url)
        if isLiveBazelServer(url, kind: kind) {
            throw FeatureFailure(message: "A Bazel server is still running for this folder. Nothing was deleted.")
        }
        if let session = ClaudeSessionActivity.session(containing: url),
           ClaudeSessionActivity.isLive(session, activity: activity, now: now,
                                        ignoringDirectoryTimestamps: ignoringSessionDirectoryTimestamps) {
            throw FeatureFailure(message: "A Claude session still uses this folder. Nothing was deleted.")
        }
        let current = try survey(url, kind: kind)
        #if !MAC_APP_STORE
        try SwiftPMCheckoutGuard.verify(url, kind: kind)
        #endif
        let orphaned = isOrphanedWorkspace(url, kind: kind)
        guard let risk = risk(kind, current, now: now, orphanedWorkspace: orphaned), risk <= candidate.risk else {
            throw FeatureFailure(message: "The folder changed after the scan. Scan again.")
        }
    }

    private static func isLiveBazelServer(_ url: URL, kind: TemporaryBuildOutput.Kind) -> Bool {
        #if MAC_APP_STORE
        // In App Sandbox, Seatbelt blocks probing external server PIDs with EPERM, so fail closed whenever server.pid.txt is present.
        return kind == .bazelOutputBase && BazelWorkspaceStatus.hasServerPIDFile(outputBase: url)
        #else
        return kind == .bazelOutputBase && BazelWorkspaceStatus.isServerRunning(outputBase: url)
        #endif
    }

    private static func isOrphanedWorkspace(_ url: URL, kind: TemporaryBuildOutput.Kind) -> Bool {
        #if MAC_APP_STORE
        // Under App Sandbox, probing WorkspacePath outside authorized bookmarks returns EPERM
        // during deletion when only DerivedData's bookmark is active; disable consistently in MAS.
        return false
        #else
        switch kind {
        case .xcodeProjectBuild:
            return XcodeWorkspaceStatus.check(derivedDataFolder: url).isMissing
        case .bazelOutputBase:
            return BazelWorkspaceStatus.check(outputBase: url).isMissing
        default:
            return false
        }
        #endif
    }

    /// `.xcresult` and `.app` bundles directly in /private/tmp, or one folder down.
    static func looseBundles(in root: URL = TemporaryBuildOutput.temporaryRoot) -> [URL] {
        let manager = FileManager.default
        func children(_ folder: URL) -> [URL] {
            ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).map { folder.appending(path: $0) }
        }
        let claude = TemporaryBuildOutput.claudeRoot.path
        var result: [URL] = []
        for child in children(root) where child.path != claude && TemporaryBuildOutput.isRealDirectory(child) {
            if isBundleName(child) { result.append(child); continue }
            result += children(child).filter { isBundleName($0) && TemporaryBuildOutput.isRealDirectory($0) }
        }
        return result.map(CleanupPath.fileURL)
    }

    private static func isBundleName(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".xcresult") || name.hasSuffix(".app")
    }

    /// Agent folders whose videos can be the only copy, such as reference clips or screen recordings.
    private static let mayHoldOnlyCopies: Set<TemporaryBuildOutput.Kind> = [.scratchpad, .codexVisualizationDay, .codexSessionDay]

    /// The kind's risk, raised to high when an agent folder holds video files, or low for orphaned DerivedData.
    static func risk(_ kind: TemporaryBuildOutput.Kind, _ survey: FolderSurvey, now: Date,
                     orphanedWorkspace: Bool = false) -> RiskLevel? {
        let idle = survey.idle(at: now)
        if orphanedWorkspace, kind == .xcodeProjectBuild || kind == .bazelOutputBase {
            return idle >= TemporaryBuildOutput.hour ? .low : nil
        }
        guard let base = TemporaryBuildOutput.risk(kind, idle: idle) else { return nil }
        return survey.mediaBytes > 0 && mayHoldOnlyCopies.contains(kind) ? .high : base
    }

    private static func reason(_ kind: TemporaryBuildOutput.Kind, _ survey: FolderSurvey, now: Date,
                               orphanedWorkspace: Bool = false) -> String {
        if orphanedWorkspace, kind == .xcodeProjectBuild || kind == .bazelOutputBase {
            let idle = survey.idle(at: now)
            let age = idle >= 2 * TemporaryBuildOutput.day
                ? "\(Int(idle / TemporaryBuildOutput.day)) days"
                : "\(Int(idle / TemporaryBuildOutput.hour)) hours"
            let label = kind == .bazelOutputBase ? "Bazel output base" : "Xcode DerivedData"
            return "\(label) whose workspace no longer exists (no changes for \(age)). The whole folder is deleted."
        }
        let reason = TemporaryBuildOutput.reason(kind, idle: survey.idle(at: now))
        guard survey.mediaBytes > 0, mayHoldOnlyCopies.contains(kind) else { return reason }
        return reason + " It holds video files. Keep them if no other copy exists."
    }

    private static func survey(_ url: URL, kind: TemporaryBuildOutput.Kind,
                               acceptsChangeDate: (Date) -> Bool = { _ in true }) throws -> FolderSurvey {
        let symlinkedGit = TemporaryBuildOutput.allowSymlinkedGitUnder(kind)
        #if MAC_APP_STORE
        return try FolderSurvey.read(url, gitAllowedUnder: [], allowSymlinkedGitUnder: symlinkedGit, acceptsChangeDate: acceptsChangeDate)
        #else
        return try FolderSurvey.read(url, gitAllowedUnder: TemporaryBuildOutput.gitAllowedUnder(kind),
                                     allowSymlinkedGitUnder: symlinkedGit, acceptsChangeDate: acceptsChangeDate)
        #endif
    }
}
