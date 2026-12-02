import Darwin
import Foundation

/// Explicit folder authorization is separate from the scanner's global allowlist.
enum ScheduledFolderPolicy {
    static func withScheduleAccess<T>(
        _ schedule: CleanupSchedule,
        bookmarkStore: SandboxBookmarkStore = .shared,
        _ body: (URL?) throws -> T
    ) throws -> T {
        #if MAC_APP_STORE
        if let bookmarkData = schedule.bookmarkData {
            return try SandboxBookmarkStore.withBookmarkAccess(bookmarkData) { root in
                try body(root)
            }
        }
        return try bookmarkStore.withAccess(to: schedule.folder) { root in
            try body(root)
        }
        #else
        return try body(nil)
        #endif
    }

    static func identity(of folder: URL, scope: CleanupSchedule.Scope = .folderContents,
                         home: URL = AppDistribution.realHomeDirectory(),
                         anchorRoot: URL? = nil) throws -> FileIdentity {
        guard folder.isFileURL, folder.host == nil || folder.host == "localhost" else {
            throw FeatureFailure(message: "Choose a local folder.")
        }
        let url = CleanupPath.fileURL(folder)
        let path = url.path.lowercased()
        let home = CleanupPath.fileURL(home)
        let containerHome = CleanupPath.fileURL(FileManager.default.homeDirectoryForCurrentUser)
        var protected = ["/", "/Users", "/Volumes", "/private", "/private/tmp", "/private/var", "/tmp",
                         "/var", home.path, home.appending(path: "Developer").path,
                         home.appending(path: "Library").path]
        if containerHome != home {
            protected += [containerHome.path, containerHome.appending(path: "Library").path]
        }
        let system = ["/system", "/library", "/applications", "/usr", "/bin", "/sbin", "/etc", "/dev",
                      "/private/etc", "/private/var/db", "/private/var/run", "/private/var/root", "/private/var/log", "/private/var/vm"]
        guard !protected.map({ $0.lowercased() }).contains(path), url.pathComponents.count > 2,
              !(url.pathComponents.count == 3 && path.hasPrefix("/volumes/")),
              !system.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !url.pathComponents.contains(where: { $0.lowercased() == ".git" || $0.lowercased().hasSuffix(".app") }) else {
            throw FeatureFailure(message: "Choose a specific cleanup folder, outside system folders, apps, and Git data.")
        }
        if let executable = Bundle.main.executableURL.map(CleanupPath.fileURL),
           executable.path.lowercased().hasPrefix(path + "/") {
            throw FeatureFailure(message: "The folder contains the running DiskSage executable.")
        }
        var appDataBases = [home]
        if containerHome != home { appDataBases.append(containerHome) }
        let appData = appDataBases.flatMap { base in
            ["Library/Application Support/DiskSage", "Library/Logs/DiskSage"]
                .map { base.appending(path: $0).path.lowercased() }
        }
        guard !appData.contains(where: { path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") }) else {
            throw FeatureFailure(message: "DiskSage’s settings, agent connection, and cleanup logs cannot be scheduled for deletion.")
        }
        var current: URL
        let components: ArraySlice<String>
        var info = stat()
        if let anchor = anchorRoot.map(CleanupPath.fileURL) {
            guard url.path == anchor.path || url.path.hasPrefix(anchor.path + "/") else {
                throw FeatureFailure(message: "The scheduled folder is outside its authorized folder.")
            }
            guard lstat(anchor.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw FeatureFailure(message: "A folder path component is missing, inaccessible, or symlinked: \(anchor.path)")
            }
            current = anchor
            components = url.pathComponents.dropFirst(anchor.pathComponents.count)
        } else {
            current = URL(fileURLWithPath: "/", isDirectory: true)
            components = url.pathComponents.dropFirst()
        }
        for component in components {
            current.append(path: component)
            guard lstat(current.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw FeatureFailure(message: "A folder path component is missing, inaccessible, or symlinked: \(current.path)")
            }
        }
        if scope != .lowRisk { try WorktreePathGuard.rejectSourceContainers(url) }
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// Runs at scan and again before deletion. Keep rules added after the schedule was authorized still apply.
    static func validate(_ schedule: CleanupSchedule, keep: KeepRules = .current(),
                         home: URL = AppDistribution.realHomeDirectory(),
                         simctl: SimulatorInventory.Run = SimulatorInventory.simctl,
                         anchorRoot: URL? = nil) throws {
        guard !keep.keeps(schedule.folder) else {
            throw SafetyPolicyError.refused("A keep rule in Settings protects this folder or something inside it.")
        }
        // A schedule over simulator data must not reach a device whose name is kept. If simctl fails, nothing is deleted.
        if AppDistribution.supportsSimulators, !keep.simulatorNames.isEmpty {
            let matchingSets = SimulatorInventory.DeviceSet.allCases.filter {
                KeepRules(paths: [$0.root(home: home).path]).keeps(schedule.folder)
            }
            if !matchingSets.isEmpty {
                let kept = try matchingSets.flatMap {
                    try SimulatorInventory.keptDeviceFolders(keep, in: $0, home: home, run: simctl)
                }
                guard !KeepRules(paths: kept.map(\.path)).keeps(schedule.folder) else {
                    throw SafetyPolicyError.refused("A keep rule in Settings protects a simulator in this folder.")
                }
            }
        }
        guard try identity(of: schedule.folder, scope: schedule.scope, home: home, anchorRoot: anchorRoot) == schedule.folderIdentity else {
            throw FeatureFailure(message: "The scheduled folder was replaced. Choose it again to authorize the new folder.")
        }
        if schedule.scope == .lowRisk {
            _ = try lowRiskCategory(schedule.folder, home: home, authorizedRoots: anchorRoot.map { [$0] })
        }
    }

    static func lowRiskCategory(_ folder: URL,
                                home: URL = AppDistribution.realHomeDirectory(),
                                authorizedRoots: [URL]? = nil) throws -> CandidateCategory {
        guard let rule = GeneratedCleanupScope.rule(for: folder, home: home, authorizedRoots: authorizedRoots) else {
            throw FeatureFailure(message: "Choose a recognized generated-file folder, or explicitly authorize all folder contents.")
        }
        return rule == .buildArtifacts || rule == .goBuild ? .build : .cache
    }

    static func scan(_ schedule: CleanupSchedule,
                     home: URL = AppDistribution.realHomeDirectory(),
                     activity: GeneratedFileDeleter.Activity = { try CleanupActivity.capture() },
                     bookmarkStore: SandboxBookmarkStore = .shared) throws -> [CleanupCandidate] {
        try withScheduleAccess(schedule, bookmarkStore: bookmarkStore) { anchorRoot in
            try validate(schedule, home: home, anchorRoot: anchorRoot)
            let authorizedRoots = anchorRoot.map { [$0] }
            let category: CandidateCategory = schedule.scope == .lowRisk
                ? try lowRiskCategory(schedule.folder, home: home, authorizedRoots: authorizedRoots)
                : .cache
            let currentActivity = try activity()
            try currentActivity.requireIdle(schedule.folder)
            if schedule.scope == .lowRisk {
                guard let rule = GeneratedCleanupScope.rule(for: schedule.folder, home: home, authorizedRoots: authorizedRoots),
                      let target = try GeneratedFileDeleter.inspect(schedule.folder, name: schedule.folder.lastPathComponent,
                        category: category, rule: rule, activity: currentActivity,
                        policy: SafetyPolicy(home: home, authorizedRoots: authorizedRoots),
                        anchorRoot: anchorRoot) else { return [] }
                return [target]
            }
            guard !Task.isCancelled else { throw CancellationError() }
            let size = DiskScanner.allocatedSize(of: schedule.folder) ?? 0
            guard !Task.isCancelled else { throw CancellationError() }
            // Empty directories and zero-byte entries still need scheduled cleanup.
            let children = try FileManager.default.contentsOfDirectory(atPath: schedule.folder.path)
            guard !children.isEmpty else { return [] }
            return [CleanupCandidate(url: schedule.folder, name: schedule.folder.lastPathComponent,
                category: category, size: size, risk: schedule.scope == .lowRisk ? .low : .medium,
                reason: "Scheduled folder cleanup; the selected folder remains.",
                identity: schedule.folderIdentity, deletionMode: .contents)]
        }
    }

    static func delete(_ schedule: CleanupSchedule, candidates: [CleanupCandidate],
                       repository: CleanupScheduleRepository = .standard,
                       logger: CleanupLogger = .shared,
                       home: URL = AppDistribution.realHomeDirectory(),
                       bookmarkStore: SandboxBookmarkStore = .shared,
                       trash: @escaping TrashDeletionService.TrashHandler = TrashDeletionService.defaultTrash,
                       progress: @escaping @Sendable (CleanupProgress) async -> Void) async -> CleanupReport {
        let home = CleanupPath.fileURL(home)
        let service = CleanupService(logger: logger, home: home, remove: { candidate, removed in
            guard let current = try repository.load().first(where: { $0.id == schedule.id }),
                  current.isEnabled, current.hasSameAuthorization(as: schedule),
                  current.revision == schedule.revision,
                  candidate.url.standardizedFileURL.path == schedule.folder.standardizedFileURL.path,
                  candidate.deletionMode == (schedule.scope == .lowRisk ? .generatedFiles : .contents), candidate.identity == schedule.folderIdentity else {
                throw FeatureFailure(message: "The schedule was paused, removed, or its folder authorization changed.")
            }
            #if MAC_APP_STORE
            return try withScheduleAccess(current, bookmarkStore: bookmarkStore) { anchorRoot in
                try validate(current, home: home, anchorRoot: anchorRoot)
                let root = anchorRoot ?? current.folder
                if current.scope == .lowRisk {
                    return try TrashDeletionService.trashGeneratedFiles(
                        candidate,
                        policy: SafetyPolicy(home: home, authorizedRoots: anchorRoot.map { [$0] }),
                        activity: { try CleanupActivity.capture() },
                        anchorRoot: root,
                        entryRemoved: removed,
                        trash: trash
                    )
                }
                try CleanupActivity.capture().requireIdle(candidate.url)
                try TrashDeletionService.trashContents(candidate, anchorRoot: root, entryRemoved: removed, trash: trash)
                return nil
            }
            #else
            try validate(current, home: home)
            if current.scope == .lowRisk {
                return try GeneratedFileDeleter.delete(candidate, policy: SafetyPolicy(home: home), entryRemoved: removed)
            }
            try CleanupActivity.capture().requireIdle(candidate.url)
            try SecureFileDeleter.delete(candidate, entryRemoved: removed)
            return nil
            #endif
        })
        return await service.delete(candidates, trigger: .scheduled, progress: progress)
    }
}
