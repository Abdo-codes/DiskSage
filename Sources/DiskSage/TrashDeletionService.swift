import Darwin
import Foundation

/// App Sandbox-compliant cleanup service that moves verified targets and generated-file sets
/// to the macOS Trash (`FileManager.trashItem`) using descriptor-anchored checks rooted at
/// the user-authorized security-scoped folder.
enum TrashDeletionService {
    typealias TrashHandler = @Sendable (URL) throws -> Void

    static let defaultTrash: TrashHandler = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    static func trashItem(
        _ candidate: CleanupCandidate,
        anchorRoot: URL,
        entryRemoved: () -> Void,
        trash: TrashHandler = defaultTrash
    ) throws {
        let target = CleanupPath.fileURL(candidate.url)
        let anchor = CleanupPath.fileURL(anchorRoot)
        guard target.path.hasPrefix(anchor.path + "/") else {
            throw SafetyPolicyError.refused("Target must sit inside its authorized folder to move to Trash.")
        }
        let fd = try SecureFileDeleter.openDirectoryChain(to: target, anchorRoot: anchor)
        var info = stat()
        let fstatOK = fstat(fd, &info) == 0
        let fstatErrno = errno
        close(fd)
        guard fstatOK else {
            throw SecureDeletionError.systemCall("Inspecting \(target.path)", fstatErrno)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw SafetyPolicyError.refused("Cleanup targets must be directories.")
        }
        if candidate.identity != FileIdentity(device: 0, inode: 0) {
            guard UInt64(info.st_dev) == candidate.identity.device,
                  UInt64(info.st_ino) == candidate.identity.inode else {
                throw SecureDeletionError.identityChanged
            }
        }
        try trash(target)
        entryRemoved()
    }

    static func trashContents(
        _ candidate: CleanupCandidate,
        anchorRoot: URL,
        allowGit: Bool = false,
        entryRemoved: () -> Void,
        trash: TrashHandler = defaultTrash
    ) throws {
        let target = CleanupPath.fileURL(candidate.url)
        let anchor = CleanupPath.fileURL(anchorRoot)
        guard target.path == anchor.path || target.path.hasPrefix(anchor.path + "/") else {
            throw SafetyPolicyError.refused("Target is outside its authorized folder.")
        }
        let fd = try SecureFileDeleter.openDirectoryChain(to: target, anchorRoot: anchor)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw SecureDeletionError.systemCall("Inspecting \(target.path)", errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw SafetyPolicyError.refused("Cleanup targets must be directories.")
        }
        let expectedIdentity = FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
        if candidate.identity != FileIdentity(device: 0, inode: 0) {
            guard expectedIdentity == candidate.identity else {
                throw SecureDeletionError.identityChanged
            }
        }
        guard let verifiedPath = GeneratedFileDeleter.directoryPath(of: fd) else {
            throw SecureDeletionError.identityChanged
        }
        let names = try readDirectoryNames(from: fd)
        if !allowGit && names.contains(where: { $0.lowercased() == ".git" }) {
            throw SafetyPolicyError.refused("Git data is never a cleanup target.")
        }
        for name in names {
            try Task.checkCancellation()
            if !allowGit, name.lowercased() == ".git" {
                throw SafetyPolicyError.refused("Git data is never a cleanup target.")
            }
            guard GeneratedFileDeleter.directoryPath(of: fd) == verifiedPath else {
                throw SecureDeletionError.identityChanged
            }
            let checkFD = try SecureFileDeleter.openDirectoryChain(to: target, anchorRoot: anchor)
            var checkInfo = stat()
            let checkOK = fstat(checkFD, &checkInfo) == 0
            let checkErrno = errno
            close(checkFD)
            guard checkOK else {
                throw SecureDeletionError.systemCall("Inspecting \(target.path)", checkErrno)
            }
            guard FileIdentity(device: UInt64(checkInfo.st_dev), inode: UInt64(checkInfo.st_ino)) == expectedIdentity else {
                throw SecureDeletionError.identityChanged
            }
            let child = target.appending(path: name)
            var childInfo = stat()
            if fstatat(fd, name, &childInfo, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw SecureDeletionError.systemCall("Inspecting \(child.path)", errno)
            }
            guard UInt64(childInfo.st_dev) == expectedIdentity.device else {
                throw SecureDeletionError.crossedFilesystem(child.path)
            }
            try trash(child)
            entryRemoved()
        }
    }

    private static func readDirectoryNames(from fd: Int32) throws -> [String] {
        let duplicate = dup(fd)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            let code = errno
            if duplicate >= 0 { close(duplicate) }
            throw SecureDeletionError.systemCall("Reading directory contents", code)
        }
        defer { closedir(directory) }
        rewinddir(directory)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 {
                    throw SecureDeletionError.systemCall("Reading directory contents", errno)
                }
                break
            }
            let name: String? = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let name else {
                throw FeatureFailure(message: "A filename could not be verified.")
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names.sorted()
    }

    /// Moves only unchanged generated files from `candidate` into a single staging directory
    /// inside `candidate.url`, then moves that single staging directory to the Trash so Finder's
    /// Trash receives one clean grouped folder rather than thousands of individual entries.
    @discardableResult
    static func trashGeneratedFiles(
        _ candidate: CleanupCandidate,
        policy: SafetyPolicy = SafetyPolicy(),
        activity: GeneratedFileDeleter.Activity = { try CleanupActivity.capture() },
        anchorRoot: URL,
        now: () -> Date = Date.init,
        alreadyDeletedChildren: Set<String> = [],
        beforeEntry: (Int) throws -> Void = { _ in },
        entryRemoved: () -> Void,
        trash: TrashHandler = defaultTrash
    ) throws -> CleanupRemoval {
        try policy.validate(candidate)
        guard let snapshot = candidate.generatedSnapshot else { throw SecureDeletionError.identityChanged }
        let current = try activity()
        try current.requireIdle(candidate.url, rule: snapshot.rule)
        let inventory = try GeneratedFileInventory.read(
            candidate.url,
            rule: snapshot.rule,
            cutoff: snapshot.cutoff,
            activity: GeneratedActivityScope.of(candidate.url, rule: snapshot.rule, home: policy.home),
            handsOff: snapshot.handsOffWholeFolders == true
                ? GeneratedFileDeleter.wholeFolderRule(activity: current, cutoff: snapshot.cutoff, home: policy.home, bazelRoot: policy.bazelRoot, authorizedRoots: policy.authorizedRoots)
                : { _ in false },
            anchorRoot: anchorRoot
        )
        guard inventory.rootIdentity == candidate.identity else { throw SecureDeletionError.identityChanged }
        let hasDeletedChild = GeneratedFileDeleter.hasDeletedDescendant(in: alreadyDeletedChildren, ancestor: candidate.url)
        let entries = try GeneratedFileDeleter.unchangedEntries(
            inventory,
            snapshot: snapshot,
            size: candidate.size,
            hasDeletedDescendant: hasDeletedChild
        ).sorted { lhs, rhs in
            let lhsParent = lhs.parts.dropLast()
            let rhsParent = rhs.parts.dropLast()
            if !lhsParent.elementsEqual(rhsParent) {
                return lhsParent.lexicographicallyPrecedes(rhsParent)
            }
            return (lhs.parts.last ?? "") < (rhs.parts.last ?? "")
        }
        if entries.isEmpty {
            return CleanupRemoval(removedBytes: 0, skippedFiles: snapshot.fileCount,
                                  overrideNote: "Already removed with a selected project folder.")
        }
        try activity().requireIdle(candidate.url, rule: snapshot.rule)

        let stagingName = ".DiskSage-Trash-\(UUID().uuidString)"
        let targetRoot = CleanupPath.fileURL(candidate.url)
        let stagingURL = targetRoot.appending(path: stagingName, directoryHint: .isDirectory)

        var movedBytes: Int64 = 0
        var movedFiles = 0
        var stagedEntries: [[String]] = []
        var lastActivityCheck = now()
        let uid = getuid()
        var rootFD: Int32 = -1
        var rootOriginalMode: mode_t?
        var stagingRootFD: Int32 = -1
        var verifiedRootPath: String?
        var currentParentParts: [String]?
        var currentParentFD: Int32 = -1
        var verifiedParentPath: String?
        var currentParentOriginalMode: mode_t?

        func closeCurrentParent() throws {
            let fd = currentParentFD
            let originalMode = currentParentOriginalMode
            currentParentFD = -1
            currentParentParts = nil
            verifiedParentPath = nil
            currentParentOriginalMode = nil
            guard fd >= 0 else { return }
            defer { close(fd) }
            if let originalMode, fchmod(fd, originalMode) != 0 {
                throw SecureDeletionError.systemCall("Restoring compiler-cache permissions", errno)
            }
        }

        func closeStagingRoot() {
            if stagingRootFD >= 0 {
                close(stagingRootFD)
                stagingRootFD = -1
            }
        }

        func closeRoot(restoreMode: Bool) {
            if rootFD >= 0 {
                if restoreMode, let original = rootOriginalMode {
                    _ = fchmod(rootFD, original)
                    rootOriginalMode = nil
                }
                close(rootFD)
                rootFD = -1
            } else if restoreMode, let original = rootOriginalMode {
                if let reopenedFD = try? GeneratedFileDeleter.openVerifiedRoot(for: candidate, anchorRoot: anchorRoot) {
                    _ = fchmod(reopenedFD, original)
                    close(reopenedFD)
                }
                rootOriginalMode = nil
            }
            verifiedRootPath = nil
        }

        func ensureStagingDirectory(from rootFD: Int32) throws -> Int32 {
            if mkdirat(rootFD, stagingName, 0o700) != 0 {
                let code = errno
                if code == EACCES, let original = makeOwnedDirectoryWritable(rootFD) {
                    if rootOriginalMode == nil { rootOriginalMode = original }
                    guard mkdirat(rootFD, stagingName, 0o700) == 0 else {
                        throw SecureDeletionError.systemCall("Creating Trash staging folder", errno)
                    }
                } else {
                    throw SecureDeletionError.systemCall("Creating Trash staging folder", code)
                }
            }
            let fd = openat(rootFD, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                throw SecureDeletionError.systemCall("Opening Trash staging folder", errno)
            }
            return fd
        }

        defer {
            _ = try? closeCurrentParent()
            closeStagingRoot()
            closeRoot(restoreMode: true)
        }

        do {
            rootFD = try GeneratedFileDeleter.openVerifiedRoot(for: candidate, anchorRoot: anchorRoot)
            verifiedRootPath = GeneratedFileDeleter.directoryPath(of: rootFD)
            stagingRootFD = try ensureStagingDirectory(from: rootFD)

            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                try beforeEntry(index)
                if index > 0 && now().timeIntervalSince(lastActivityCheck) >= 2 {
                    try closeCurrentParent()
                    closeStagingRoot()
                    closeRoot(restoreMode: false)
                    try activity().requireIdle(candidate.url, rule: snapshot.rule)
                    lastActivityCheck = now()
                }
                guard let name = entry.parts.last, !name.isEmpty else {
                    throw SecureDeletionError.identityChanged
                }
                let parentParts = Array(entry.parts.dropLast())
                let reuseCachedParent = currentParentParts == parentParts && currentParentFD >= 0
                    && verifiedParentPath != nil && verifiedRootPath != nil && stagingRootFD >= 0
                if reuseCachedParent {
                    guard GeneratedFileDeleter.directoryPath(of: rootFD) == verifiedRootPath else {
                        throw SecureDeletionError.identityChanged
                    }
                    guard GeneratedFileDeleter.directoryPath(of: currentParentFD) == verifiedParentPath else {
                        throw SecureDeletionError.identityChanged
                    }
                } else {
                    try closeCurrentParent()
                    if rootFD >= 0 {
                        if let expectedRoot = verifiedRootPath {
                            guard GeneratedFileDeleter.directoryPath(of: rootFD) == expectedRoot else {
                                throw SecureDeletionError.identityChanged
                            }
                        } else {
                            closeStagingRoot()
                            closeRoot(restoreMode: false)
                        }
                    }
                    if rootFD < 0 {
                        rootFD = try GeneratedFileDeleter.openVerifiedRoot(for: candidate, anchorRoot: anchorRoot)
                        verifiedRootPath = GeneratedFileDeleter.directoryPath(of: rootFD)
                        stagingRootFD = openat(rootFD, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard stagingRootFD >= 0 else {
                            throw SecureDeletionError.systemCall("Reopening Trash staging folder", errno)
                        }
                    }
                    currentParentFD = try GeneratedFileDeleter.openVerifiedParent(
                        from: rootFD, parentParts: parentParts[...],
                        device: candidate.identity.device, uid: uid
                    )
                    currentParentParts = parentParts
                    verifiedParentPath = GeneratedFileDeleter.directoryPath(of: currentParentFD)
                }

                var actual = stat()
                guard fstatat(currentParentFD, name, &actual, AT_SYMLINK_NOFOLLOW) == 0,
                      actual.st_mode & S_IFMT == S_IFREG, GeneratedFileStamp(actual) == entry.stamp else {
                    throw SecureDeletionError.identityChanged
                }

                let stagingParentFD = try openOrCreateStagingSubdirectory(from: stagingRootFD, parts: parentParts)
                defer { if stagingParentFD != stagingRootFD { close(stagingParentFD) } }

                if renameat(currentParentFD, name, stagingParentFD, name) != 0 {
                    let code = errno
                    var parentInfo = stat()
                    guard code == EACCES, currentParentOriginalMode == nil,
                          fstat(currentParentFD, &parentInfo) == 0, parentInfo.st_uid == uid,
                          parentInfo.st_mode & S_IWUSR == 0, parentInfo.st_flags == 0 else {
                        throw SecureDeletionError.systemCall("Staging generated file for Trash", code)
                    }
                    let original = parentInfo.st_mode & 0o7777
                    guard fchmod(currentParentFD, original | S_IWUSR) == 0 else {
                        throw SecureDeletionError.systemCall("Preparing owned compiler cache", errno)
                    }
                    currentParentOriginalMode = original
                    guard renameat(currentParentFD, name, stagingParentFD, name) == 0 else {
                        throw SecureDeletionError.systemCall("Staging generated file for Trash", errno)
                    }
                }
                movedBytes += entry.stamp.allocated
                movedFiles += 1
                stagedEntries.append(entry.parts)
                entryRemoved()
            }

            try closeCurrentParent()
            closeStagingRoot()
        } catch {
            let stagingError = error
            _ = try? closeCurrentParent()
            closeStagingRoot()
            if movedFiles > 0 {
                do {
                    try trash(stagingURL)
                    closeRoot(restoreMode: true)
                } catch {
                    restoreStagedFiles(
                        stagedEntries: stagedEntries,
                        rootFD: rootFD,
                        stagingName: stagingName,
                        candidate: candidate,
                        anchorRoot: anchorRoot,
                        uid: uid
                    )
                    closeRoot(restoreMode: true)
                    throw stagingError
                }
                throw PartialCleanupFailure(removedBytes: movedBytes, removedFiles: movedFiles, reason: stagingError.localizedDescription)
            }
            if rootFD >= 0 {
                _ = unlinkat(rootFD, stagingName, AT_REMOVEDIR)
            }
            closeRoot(restoreMode: true)
            throw stagingError
        }

        // Keep rootFD writable (if we temporarily unlocked it) until stagingURL moves out to Trash,
        // then restore its original permissions before returning.
        if movedFiles > 0 {
            do {
                try trash(stagingURL)
            } catch {
                restoreStagedFiles(
                    stagedEntries: stagedEntries,
                    rootFD: rootFD,
                    stagingName: stagingName,
                    candidate: candidate,
                    anchorRoot: anchorRoot,
                    uid: uid
                )
                closeRoot(restoreMode: true)
                throw error
            }
        } else if rootFD >= 0 {
            _ = unlinkat(rootFD, stagingName, AT_REMOVEDIR)
        }
        closeRoot(restoreMode: true)

        return CleanupRemoval(removedBytes: movedBytes, skippedFiles: snapshot.fileCount - entries.count)
    }

    private static func restoreStagedFiles(
        stagedEntries: [[String]],
        rootFD: Int32,
        stagingName: String,
        candidate: CleanupCandidate,
        anchorRoot: URL,
        uid: uid_t
    ) {
        guard !stagedEntries.isEmpty else { return }
        let ownedRootFD: Int32
        let shouldCloseOwnedRoot: Bool
        if rootFD >= 0 {
            ownedRootFD = rootFD
            shouldCloseOwnedRoot = false
        } else if let reopened = try? GeneratedFileDeleter.openVerifiedRoot(for: candidate, anchorRoot: anchorRoot) {
            ownedRootFD = reopened
            shouldCloseOwnedRoot = true
        } else {
            return
        }
        defer {
            if shouldCloseOwnedRoot {
                close(ownedRootFD)
            }
        }

        var localRootOriginalMode: mode_t?
        let stagingFD = openat(ownedRootFD, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagingFD >= 0 else { return }
        defer {
            if let localRootOriginalMode {
                _ = fchmod(ownedRootFD, localRootOriginalMode)
            }
            close(stagingFD)
        }

        var stagedSubdirs = Set<[String]>()
        for parts in stagedEntries.reversed() {
            guard let name = parts.last, !name.isEmpty else { continue }
            let parentParts = Array(parts.dropLast())
            if !parentParts.isEmpty {
                for length in 1...parentParts.count {
                    stagedSubdirs.insert(Array(parentParts.prefix(length)))
                }
            }
            guard let srcParentFD = openExistingSubdirectory(from: stagingFD, parts: parentParts) else { continue }
            defer { if srcParentFD != stagingFD { close(srcParentFD) } }
            guard let dstParentFD = try? GeneratedFileDeleter.openVerifiedParent(
                from: ownedRootFD, parentParts: parentParts[...],
                device: candidate.identity.device, uid: uid
            ) else { continue }
            var dstOriginalMode: mode_t?
            defer {
                if let dstOriginalMode {
                    _ = fchmod(dstParentFD, dstOriginalMode)
                }
                close(dstParentFD)
            }
            var existing = stat()
            guard fstatat(dstParentFD, name, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                continue
            }
            if renameat(srcParentFD, name, dstParentFD, name) != 0 {
                if errno == EACCES, let original = makeOwnedDirectoryWritable(dstParentFD) {
                    dstOriginalMode = original
                    _ = renameat(srcParentFD, name, dstParentFD, name)
                }
            }
        }

        for dirParts in stagedSubdirs.sorted(by: { $0.count > $1.count }) {
            guard let name = dirParts.last, !name.isEmpty else { continue }
            let parentParts = Array(dirParts.dropLast())
            guard let parentFD = openExistingSubdirectory(from: stagingFD, parts: parentParts) else { continue }
            defer { if parentFD != stagingFD { close(parentFD) } }
            _ = unlinkat(parentFD, name, AT_REMOVEDIR)
        }

        if unlinkat(ownedRootFD, stagingName, AT_REMOVEDIR) != 0, errno == EACCES {
            if let original = makeOwnedDirectoryWritable(ownedRootFD) {
                localRootOriginalMode = original
                _ = unlinkat(ownedRootFD, stagingName, AT_REMOVEDIR)
            }
        }
    }

    private static func openExistingSubdirectory(from stagingRootFD: Int32, parts: [String]) -> Int32? {
        if parts.isEmpty { return stagingRootFD }
        var current = fcntl(stagingRootFD, F_DUPFD_CLOEXEC, 0)
        guard current >= 0 else { return nil }
        for component in parts {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(current)
            guard next >= 0 else { return nil }
            current = next
        }
        return current
    }

    private static func openOrCreateStagingSubdirectory(from stagingRootFD: Int32, parts: [String]) throws -> Int32 {
        if parts.isEmpty { return stagingRootFD }
        var current = fcntl(stagingRootFD, F_DUPFD_CLOEXEC, 0)
        guard current >= 0 else {
            throw SecureDeletionError.systemCall("Duplicating Trash staging folder", errno)
        }
        do {
            for component in parts {
                if mkdirat(current, component, 0o700) != 0 && errno != EEXIST {
                    throw SecureDeletionError.systemCall("Creating Trash staging subfolder", errno)
                }
                let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else {
                    throw SecureDeletionError.systemCall("Opening Trash staging subfolder", errno)
                }
                close(current)
                current = next
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    private static func makeOwnedDirectoryWritable(_ fd: Int32) -> mode_t? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IWUSR == 0, info.st_flags == 0 else { return nil }
        let original = info.st_mode & 0o7777
        guard fchmod(fd, original | S_IWUSR) == 0 else { return nil }
        return original
    }
}
