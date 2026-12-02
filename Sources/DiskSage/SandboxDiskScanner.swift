import Darwin
import Foundation

/// App Sandbox-compliant disk scanner that inspects only user-authorized security-scoped folders
/// without spawning external processes (`/usr/bin/git`, `xcrun simctl`, `lsof`, or package managers).
enum SandboxDiskScanner {
    static func scan(
        grantedRoots: [URL],
        realHome: URL = AppDistribution.realHomeDirectory(),
        rules: ProjectCacheRules = ProjectCacheRulesLoader.current(),
        keep: KeepRules = .current(),
        activity: CleanupActivity,
        inventoryLimit: Int = GeneratedFileInventory.defaultMaximumEntries,
        maximumCandidates: Int = DiskScanner.defaultMaximumCandidates,
        minimumProjectBytes: Int64 = ProjectCacheInventory.defaultMinimumBytes,
        minimumEcosystemBytes: Int64 = EcosystemCacheInventory.minimumBytes,
        now: Date = Date()
    ) -> ScanReport {
        let canonicalHome = CleanupPath.fileURL(realHome)
        let validRoots = MiseProjectDiscovery.uniqueSorted(grantedRoots)
            .filter { TemporaryBuildOutput.isRealDirectory($0) }

        guard !validRoots.isEmpty else {
            return ScanReport(
                candidates: [],
                warnings: [
                    "No folders are authorized yet. Add ~/Developer, DerivedData, or cache folders in Settings → Folders to scan."
                ]
            )
        }

        let policy = SafetyPolicy(
            home: canonicalHome,
            now: now,
            keep: keep,
            authorizedRoots: validRoots,
            projectCacheRules: rules
        )

        var warnings: [String] = []
        var wholeFolders: [CleanupCandidate] = []
        var candidates: [CleanupCandidate] = []
        var fixedPaths = Set<String>()

        // 1. Fixed generated locations covered by authorized folders.
        for (url, name, rule) in GeneratedCleanupScope.fixedLocations(home: canonicalHome) {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            let canonicalURL = CleanupPath.fileURL(url)
            guard let anchor = coveringRoot(for: canonicalURL, in: validRoots),
                  TemporaryBuildOutput.isRealDirectory(canonicalURL) else { continue }
            fixedPaths.insert(canonicalURL.path)
            guard !activity.contains(canonicalURL, rule: rule) else { continue }
            let category: CandidateCategory = (rule == .buildArtifacts || rule == .goBuild) ? .build : .cache
            let handsOff = canonicalURL == TemporaryBuildOutput.xcodeDerivedData(home: canonicalHome)
            do {
                if let candidate = try GeneratedFileDeleter.inspect(
                    canonicalURL,
                    name: name,
                    category: category,
                    rule: rule,
                    activity: activity,
                    cutoff: now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge),
                    policy: policy,
                    handsOffWholeFolders: handsOff,
                    maximumEntries: inventoryLimit,
                    anchorRoot: anchor
                ) {
                    candidates.append(candidate)
                }
            } catch let limit as InventoryLimitExceeded {
                warnings.append("\(name) was skipped. \(limit.localizedDescription)")
            } catch {
                continue
            }
        }

        // 2. Ecosystem global caches (contents only, excluding SwiftPM bare mirrors that need git verification).
        var ecosystemRules = EcosystemCacheInventory.all(home: canonicalHome)
        for root in validRoots {
            if let updater = EcosystemCacheInventory.updaterRule(for: root, home: canonicalHome),
               !ecosystemRules.contains(where: { $0.folder.path == updater.folder.path }) {
                ecosystemRules.append(updater)
            }
        }
        for rule in ecosystemRules where !rule.allowSwiftPMMirrors {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            let folder = CleanupPath.fileURL(rule.folder)
            guard coveringRoot(for: folder, in: validRoots) != nil else { continue }
            if let candidate = EcosystemCacheInventory.inspect(
                rule,
                activity: activity,
                now: now,
                home: canonicalHome,
                minimumBytes: minimumEcosystemBytes,
                authorizedRoots: validRoots
            ) {
                candidates.append(candidate)
            }
        }

        // 3. Xcode whole-folder outputs (DerivedData projects without .git, Archives, DeviceSupport) and loose bundles.
        let derivedDataRoot = TemporaryBuildOutput.xcodeDerivedData(home: canonicalHome)
        if coveringRoot(for: derivedDataRoot, in: validRoots) != nil,
           TemporaryBuildOutput.isRealDirectory(derivedDataRoot) {
            for child in subdirectories(of: derivedDataRoot) {
                guard !Task.isCancelled else { return ScanReport(candidates: []) }
                if TemporaryBuildOutput.kind(of: child, home: canonicalHome) == .xcodeProjectBuild,
                   let candidate = TemporaryBuildInspector.inspect(
                       child,
                       activity: activity,
                       now: now,
                       home: canonicalHome,
                       authorizedRoots: validRoots
                   ) {
                    wholeFolders.append(candidate)
                }
            }
        }

        let archivesRoot = TemporaryBuildOutput.xcodeArchives(home: canonicalHome)
        if coveringRoot(for: archivesRoot, in: validRoots) != nil,
           TemporaryBuildOutput.isRealDirectory(archivesRoot) {
            for dateDir in subdirectories(of: archivesRoot) {
                for archive in subdirectories(of: dateDir) {
                    guard !Task.isCancelled else { return ScanReport(candidates: []) }
                    if TemporaryBuildOutput.kind(of: archive, home: canonicalHome) == .xcodeArchive,
                       let candidate = TemporaryBuildInspector.inspect(
                           archive,
                           activity: activity,
                           now: now,
                           home: canonicalHome,
                           authorizedRoots: validRoots
                       ) {
                        wholeFolders.append(candidate)
                    }
                }
            }
        }

        for dsRoot in DeviceSupportVersion.roots(home: canonicalHome) {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            guard coveringRoot(for: dsRoot, in: validRoots) != nil,
                  TemporaryBuildOutput.isRealDirectory(dsRoot) else { continue }
            for versionDir in subdirectories(of: dsRoot) {
                if TemporaryBuildOutput.kind(of: versionDir, home: canonicalHome) == .olderDeviceSupport,
                   let candidate = TemporaryBuildInspector.inspect(
                       versionDir,
                       activity: activity,
                       now: now,
                       home: canonicalHome,
                       authorizedRoots: validRoots
                   ) {
                    wholeFolders.append(candidate)
                }
            }
        }

        // 4. Discovered build folders inside each authorized root.
        var generatedBuildRoots: [URL] = []
        for root in validRoots {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            if GeneratedCleanupScope.isBuildDirectory(root),
               !fixedPaths.contains(root.path) {
                generatedBuildRoots.append(root)
            }
            let discovery = GeneratedBuildDiscovery().discover(under: root)
            if discovery.limitReached {
                let place = displayPath(root, home: canonicalHome)
                warnings.append("The search for build folders in \(place) stopped at its safety limit. Some build folders were not checked.")
            }
            for dir in discovery.directories {
                guard !Task.isCancelled else { return ScanReport(candidates: []) }
                let canonical = CleanupPath.fileURL(dir)
                if fixedPaths.contains(canonical.path) { continue }
                let kind = TemporaryBuildOutput.kind(of: canonical, home: canonicalHome)
                if let kind, [.derivedData, .swiftPackages, .resultBundle, .appBundle].contains(kind),
                   let candidate = TemporaryBuildInspector.inspect(
                       canonical,
                       activity: activity,
                       now: now,
                       home: canonicalHome,
                       authorizedRoots: validRoots
                   ) {
                    wholeFolders.append(candidate)
                } else {
                    generatedBuildRoots.append(canonical)
                }
            }
        }

        // Whole folders already cover everything nested inside them.
        var seenWhole = Set<String>()
        wholeFolders.removeAll { !seenWhole.insert(CleanupPath.fileURL($0.url).path).inserted }
        let wholePaths = wholeFolders.map { CleanupPath.fileURL($0.url).path }
        func isCoveredByWholeFolder(_ url: URL) -> Bool {
            let path = CleanupPath.fileURL(url).path
            return wholePaths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        var seenGenerated = Set<String>()
        for dir in generatedBuildRoots {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            let canonical = CleanupPath.fileURL(dir)
            guard !isCoveredByWholeFolder(canonical),
                  seenGenerated.insert(canonical.path).inserted,
                  let anchor = coveringRoot(for: canonical, in: validRoots) else { continue }
            let name = displayPath(canonical, home: canonicalHome)
            do {
                if let candidate = try GeneratedFileDeleter.inspect(
                    canonical,
                    name: name,
                    category: .build,
                    rule: .buildArtifacts,
                    activity: activity,
                    cutoff: now.addingTimeInterval(-GeneratedCleanupPolicy.minimumAge),
                    policy: policy,
                    handsOffWholeFolders: true,
                    maximumEntries: inventoryLimit,
                    anchorRoot: anchor
                ) {
                    candidates.append(candidate)
                }
            } catch let limit as InventoryLimitExceeded {
                warnings.append("\(name) was skipped. \(limit.localizedDescription)")
            } catch {
                continue
            }
        }

        // 5. Marker-based project caches inside authorized roots (without spawning git).
        let excludedProjectWalkRoots = excludedCacheRoots(home: canonicalHome, ecosystemRules: ecosystemRules)
        for root in validRoots {
            guard !Task.isCancelled else { return ScanReport(candidates: []) }
            guard !excludedProjectWalkRoots.contains(where: { root.path == $0 || root.path.hasPrefix($0 + "/") }) else {
                continue
            }
            let projectResult = scanProjectCaches(
                under: root,
                realHome: canonicalHome,
                rules: rules,
                keep: keep,
                activity: activity,
                policy: policy,
                excludedRoots: excludedProjectWalkRoots,
                minimumBytes: minimumProjectBytes,
                now: now
            )
            candidates += projectResult.candidates
            warnings += projectResult.warnings
        }

        // Deduplicate by canonical path, validate against SafetyPolicy(authorizedRoots:), sort, and cap.
        var seenPaths = Set<String>()
        let combined = (candidates + wholeFolders).filter { candidate in
            let path = CleanupPath.fileURL(candidate.url).path
            guard seenPaths.insert(path).inserted else { return false }
            return (try? policy.validate(candidate)) != nil
        }

        let sorted = combined.sorted { lhs, rhs in
            if lhs.size != rhs.size { return lhs.size > rhs.size }
            if lhs.url.path != rhs.url.path { return lhs.url.path < rhs.url.path }
            return lhs.name < rhs.name
        }
        let capped = Array(sorted.prefix(max(1, maximumCandidates)))
        return ScanReport(candidates: capped, warnings: Task.isCancelled ? [] : warnings)
    }

    private static func scanProjectCaches(
        under root: URL,
        realHome: URL,
        rules: ProjectCacheRules,
        keep: KeepRules,
        activity: CleanupActivity,
        policy: SafetyPolicy,
        excludedRoots: Set<String>,
        minimumBytes: Int64,
        now: Date
    ) -> (candidates: [CleanupCandidate], warnings: [String]) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return ([], [])
        }

        var matched: [(URL, ProjectCacheRules.Match)] = []
        var folders = 0
        var warnings: [String] = []

        for case let rawURL as URL in walker {
            if Task.isCancelled { return ([], []) }
            guard let values = try? rawURL.resourceValues(forKeys: keys),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else { continue }
            folders += 1
            if folders > ProjectCacheInventory.projectWalkDirectoryLimit {
                warnings.append("Project cache scan in \(displayPath(root, home: realHome)) stopped at its directory limit. Some folders were not checked.")
                break
            }
            let url = CleanupPath.fileURL(rawURL)
            guard TemporaryBuildOutput.isRealDirectory(url),
                  url.path.hasPrefix(root.path + "/") else {
                walker.skipDescendants()
                continue
            }
            if rules.skip.contains(url.lastPathComponent) || excludedRoots.contains(url.path) {
                walker.skipDescendants()
                continue
            }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            if let hit = rules.match(relativePath: relative, hasMarker: { holderRel, marker in
                let holder = holderRel.isEmpty ? root : root.appending(path: holderRel, directoryHint: .isDirectory)
                return ProjectCacheRules.directoryHasEntry(holder, matching: marker)
            }) {
                matched.append((url, hit))
                walker.skipDescendants()
            }
        }

        var candidates: [CleanupCandidate] = []
        for (url, match) in matched {
            guard !Task.isCancelled else { break }
            guard !activity.contains(url), !keep.keeps(url) else { continue }
            guard (try? ProjectCacheRules.refuseInsideViolation(in: url, patterns: match.refuseInside)) == nil else { continue }
            guard let survey = try? FolderSurvey.read(url, gitAllowedUnder: []),
                  survey.bytes >= minimumBytes else { continue }
            let idle = survey.idle(at: now)
            guard idle >= rules.quietHours * 3_600,
                  let id = fileIdentity(of: url) else { continue }
            let idleHours = Int(idle / 3_600)
            let age = idleHours >= 48 ? "\(idleHours / 24) days" : "\(idleHours) hours"
            let candidate = CleanupCandidate(
                url: url,
                name: displayPath(url, home: realHome),
                category: .cache,
                size: survey.bytes,
                risk: .medium,
                reason: "Project cache (\(match.label)) with no nested repositories and no changes for \(age). Moves to Trash.",
                identity: id,
                deletionMode: .projectCache
            )
            guard (try? policy.validate(candidate)) != nil else { continue }
            candidates.append(candidate)
        }
        return (candidates, warnings)
    }

    private static func excludedCacheRoots(home: URL, ecosystemRules: [EcosystemCacheInventory.Rule]) -> Set<String> {
        var paths = Set<String>()
        paths.insert(TemporaryBuildOutput.xcodeDerivedData(home: home).path)
        paths.insert(TemporaryBuildOutput.xcodeArchives(home: home).path)
        for ds in DeviceSupportVersion.roots(home: home) { paths.insert(ds.path) }
        for (url, _, _) in GeneratedCleanupScope.fixedLocations(home: home) { paths.insert(url.path) }
        for rule in ecosystemRules { paths.insert(CleanupPath.fileURL(rule.folder).path) }
        return paths
    }

    private static func coveringRoot(for url: URL, in roots: [URL]) -> URL? {
        let target = CleanupPath.fileURL(url).path
        return roots
            .filter { target == $0.path || target.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    private static func subdirectories(of folder: URL) -> [URL] {
        guard TemporaryBuildOutput.isRealDirectory(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.sorted()
            .map { CleanupPath.fileURL(folder.appending(path: $0, directoryHint: .isDirectory)) }
            .filter { TemporaryBuildOutput.isRealDirectory($0) }
    }

    private static func displayPath(_ url: URL, home: URL) -> String {
        let canonical = CleanupPath.fileURL(url).path
        let canonicalHome = CleanupPath.fileURL(home).path
        return canonical.hasPrefix(canonicalHome + "/")
            ? "~/" + canonical.dropFirst(canonicalHome.count + 1)
            : canonical
    }

    private static func fileIdentity(of url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }
}
