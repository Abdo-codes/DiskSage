import Foundation
import Darwin

enum SafetyPolicyError: LocalizedError {
    case refused(String)

    var errorDescription: String? {
        switch self {
        case let .refused(reason): reason
        }
    }
}

struct SafetyPolicy: Sendable {
    var home = AppDistribution.realHomeDirectory()
    var now = Date()
    var keep = KeepRules.current()
    var authorizedRoots: [URL]? = nil
    var projectCacheRules: ProjectCacheRules? = nil
    var bazelRoot = TemporaryBuildOutput.bazelRoot()

    func validate(_ candidate: CleanupCandidate) throws {
        let home = CleanupPath.fileURL(self.home)
        let developer = home.appending(path: "Developer", directoryHint: .isDirectory)
        let url = CleanupPath.fileURL(candidate.url)
        let path = url.path
        guard !keep.keeps(url) else {
            throw SafetyPolicyError.refused("A keep rule in Settings protects this item.")
        }

        guard path != "/", url != home, url != developer else {
            throw SafetyPolicyError.refused("DiskSage refuses broad root directories.")
        }
        guard !url.pathComponents.contains(".git") else {
            throw SafetyPolicyError.refused("Git data is never a cleanup target.")
        }
        if let executable = Bundle.main.executableURL?.standardizedFileURL,
           executable.path.hasPrefix(url.path + "/") {
            throw SafetyPolicyError.refused("DiskSage cannot delete the directory containing its running executable.")
        }

        let grantedRoot: URL?
        if let authorizedRoots {
            guard let covering = coveringAuthorizedRoot(for: url, in: authorizedRoots) else {
                throw SafetyPolicyError.refused("The path is outside your authorized folders.")
            }
            grantedRoot = covering
        } else {
            grantedRoot = nil
        }

        if candidate.deletionMode == .generatedFiles {
            guard let snapshot = candidate.generatedSnapshot,
                  snapshot.fileCount > 0, candidate.identity != FileIdentity(device: 0, inode: 0),
                  snapshot.cutoff.timeIntervalSince1970.isFinite,
                  snapshot.cutoff <= now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge + 1), snapshot.digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  GeneratedCleanupScope.rule(for: url, home: home, authorizedRoots: authorizedRoots) == snapshot.rule else {
                throw SafetyPolicyError.refused("The generated-file scope is invalid. Scan again.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            return
        }
        if candidate.deletionMode == .simulatorDevices {
            throw SafetyPolicyError.refused("DiskSage deletes simulators one device at a time. Scan again.")
        }
        if AppDistribution.isMacAppStore,
           [.simulatorDevice, .simulatorRuntime, .toolCommand].contains(candidate.deletionMode) {
            throw SafetyPolicyError.refused("This cleanup mode is not available in the Mac App Store version.")
        }
        if candidate.deletionMode == .toolCommand {
            // The tool deletes inside its own cache. ToolCacheInventory checks activity again before it runs.
            guard ToolCache.matching(url, home: home) != nil, candidate.identity != FileIdentity(device: 0, inode: 0) else {
                throw SafetyPolicyError.refused("A tool command candidate must be a known tool cache folder.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            return
        }
        if candidate.deletionMode == .projectCache {
            // In Direct mode, Git-ignored project caches are re-checked via ProjectCacheInventory.
            // In sandboxed authorized-root mode, marker-matched caches under the granted root are verified.
            let scopeAllowed: Bool
            if let grantedRoot {
                let activeRules = projectCacheRules ?? ProjectCacheRulesLoader.current()
                scopeAllowed = url != grantedRoot && activeRules.matchDirectory(url, under: grantedRoot) != nil
            } else {
                scopeAllowed = ProjectCacheInventory.isAllowedScope(url, home: home, rules: projectCacheRules)
            }
            guard candidate.identity != FileIdentity(device: 0, inode: 0), scopeAllowed else {
                throw SafetyPolicyError.refused("A project cache candidate must match a known project cache rule.")
            }
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw SafetyPolicyError.refused("Symlinked targets are not allowed.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            do { try WorktreePathGuard.rejectSourceContainers(url) }
            catch { throw SafetyPolicyError.refused(error.localizedDescription) }
            return
        }
        if candidate.deletionMode == .simulatorDevice {
            // simctl removes the folder. SimulatorInventory checks the state and activity again before deletion.
            guard SimulatorInventory.deviceSet(for: url, home: home) != nil,
                  SimulatorDevice.isUDID(url.lastPathComponent),
                  candidate.identity != FileIdentity(device: 0, inode: 0) else {
                throw SafetyPolicyError.refused("A simulator candidate must be one device folder.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            return
        }
        if candidate.deletionMode == .simulatorRuntime {
            // simctl removes the runtime image by UUID after SimulatorRuntimeInventory re-checks live state.
            guard let runtimeID = candidate.simulatorRuntimeID,
                  SimulatorDevice.isUDID(runtimeID),
                  candidate.identity != FileIdentity(device: 0, inode: 0) else {
                throw SafetyPolicyError.refused("A simulator runtime candidate must identify one runtime UUID.")
            }
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw SafetyPolicyError.refused("Symlinked targets are not allowed.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            return
        }
        if let rule = EcosystemCacheInventory.matching(url, home: home) {
            if AppDistribution.isMacAppStore && rule.allowSwiftPMMirrors {
                throw SafetyPolicyError.refused("SwiftPM mirror verification is not available in the Mac App Store version.")
            }
            // Contents only: keep the cache directory itself and never follow symlinks or allow unverified Git checkouts.
            guard candidate.deletionMode == .contents, candidate.identity != FileIdentity(device: 0, inode: 0) else {
                throw SafetyPolicyError.refused("Ecosystem caches remove only their contents.")
            }
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw SafetyPolicyError.refused("Symlinked targets are not allowed.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            if !rule.allowSwiftPMMirrors {
                do { try WorktreePathGuard.rejectSourceContainers(url) }
                catch { throw SafetyPolicyError.refused(error.localizedDescription) }
            }
            return
        }
        if TemporaryBuildOutput.kind(of: url, home: home, bazelRoot: bazelRoot) != nil {
            // Whole temporary build folders. Git data, age, sessions and activity are checked by
            // TemporaryBuildInspector when the candidate is made and again right before deletion.
            guard candidate.deletionMode == .item else {
                throw SafetyPolicyError.refused("Temporary build output is deleted only as a whole folder.")
            }
            if let grantedRoot, url == grantedRoot {
                throw SafetyPolicyError.refused("Authorized root folders cannot be deleted as a whole item.")
            }
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw SafetyPolicyError.refused("Symlinked targets are not allowed.")
            }
            try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
            try verifyIdentity(of: url, expected: candidate.identity)
            return
        }
        let exactTargets = [
            home.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory),
            home.appending(path: "Library/Developer/Xcode/Archives", directoryHint: .isDirectory),
            home.appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory),
            home.appending(path: ".npm/_cacache", directoryHint: .isDirectory),
            URL(fileURLWithPath: "/private/var/tmp/_bazel_\(NSUserName())", isDirectory: true)
        ].map(CleanupPath.fileURL)

        let cacheRoots = [
            home.appending(path: "Library/Caches", directoryHint: .isDirectory),
            home.appending(path: ".cache", directoryHint: .isDirectory)
        ].map(CleanupPath.fileURL)

        let buildNames = Set([".build", "build", "DerivedData", "derived-data"])
        let inDeveloperOrGrantedBuild = (path.hasPrefix(developer.path + "/") || (grantedRoot.map { path.hasPrefix($0.path + "/") } ?? false))
            && buildNames.contains(url.lastPathComponent)
        guard exactTargets.contains(url) || cacheRoots.contains(where: { url.deletingLastPathComponent() == $0 }) ||
              inDeveloperOrGrantedBuild else {
            throw SafetyPolicyError.refused("The path is outside DiskSage’s cleanup allowlist.")
        }
        if let grantedRoot, candidate.deletionMode == .item, url == grantedRoot {
            throw SafetyPolicyError.refused("Authorized root folders cannot be deleted as a whole item.")
        }
        // Authorize scope before enumerating any contents (including cloud-backed folders).
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw SafetyPolicyError.refused("Symlinked targets are not allowed.")
        }
        try rejectSymlinkedAncestors(of: url, startingAt: grantedRoot)
        try verifyIdentity(of: url, expected: candidate.identity)
        do { try WorktreePathGuard.rejectSourceContainers(url) }
        catch { throw SafetyPolicyError.refused(error.localizedDescription) }
    }

    private func coveringAuthorizedRoot(for url: URL, in roots: [URL]) -> URL? {
        let target = CleanupPath.fileURL(url).path
        return roots
            .map(CleanupPath.fileURL)
            .filter { root in target == root.path || target.hasPrefix(root.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    private func rejectSymlinkedAncestors(of url: URL, startingAt anchor: URL? = nil) throws {
        var current: URL
        let components: ArraySlice<String>
        if let anchor = anchor.map(CleanupPath.fileURL) {
            guard url.path == anchor.path || url.path.hasPrefix(anchor.path + "/") else {
                throw SafetyPolicyError.refused("The path is outside your authorized folders.")
            }
            var anchorInfo = stat()
            guard lstat(anchor.path, &anchorInfo) == 0 else {
                if errno == ENOENT { return }
                throw SafetyPolicyError.refused("Unable to verify \(anchor.path).")
            }
            if (anchorInfo.st_mode & S_IFMT) == S_IFLNK {
                throw SafetyPolicyError.refused("A symlinked path component is not allowed: \(anchor.path)")
            }
            current = anchor
            components = url.pathComponents.dropFirst(anchor.pathComponents.count)
        } else {
            current = URL(fileURLWithPath: "/", isDirectory: true)
            components = url.pathComponents.dropFirst()
        }
        for component in components {
            current.append(path: component)
            var info = stat()
            guard lstat(current.path, &info) == 0 else {
                if errno == ENOENT { return }
                throw SafetyPolicyError.refused("Unable to verify \(current.path).")
            }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                throw SafetyPolicyError.refused("A symlinked path component is not allowed: \(current.path)")
            }
        }
    }

    private func verifyIdentity(of url: URL, expected: FileIdentity) throws {
        guard expected.device != 0 || expected.inode != 0 else { return }
        var info = stat()
        guard lstat(url.path, &info) == 0,
              UInt64(info.st_dev) == expected.device,
              UInt64(info.st_ino) == expected.inode else {
            throw SafetyPolicyError.refused("The item changed after it was scanned. Scan again before deleting it.")
        }
    }
}
