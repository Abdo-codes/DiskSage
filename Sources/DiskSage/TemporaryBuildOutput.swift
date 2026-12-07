import Darwin
import Foundation

/// Xcode output and agent scratch folders that builds leave in temporary folders.
/// DiskSage offers each one as a whole folder, because the parts that the
/// generated-file rule keeps (SourcePackages, app bundles, logs) are most of its size.
enum TemporaryBuildOutput {
    enum Kind: String, Sendable {
        /// A custom `-derivedDataPath` folder, found by its layout.
        case derivedData
        /// A loose `.xcresult` bundle.
        case resultBundle
        /// A loose built `.app` bundle.
        case appBundle
        /// A Claude Code session scratchpad.
        case scratchpad
        /// A SwiftPM scratch, clone or cache folder (`--scratch-path`, `-clonedSourcePackagesDirPath`, `--cache-path`).
        case swiftPackages
        /// One day of Codex screenshots and recordings: `~/.codex/visualizations/<yyyy>/<mm>/<dd>`.
        case codexVisualizationDay
        /// One day of Codex session transcripts: `~/.codex/sessions/<yyyy>/<mm>/<dd>`.
        case codexSessionDay
        /// One project folder in Xcode's DerivedData: `<Project>-<28 letters>`.
        case xcodeProjectBuild
        /// One `.xcarchive` bundle in `~/Library/Developer/Xcode/Archives/<date>/<app>.xcarchive`.
        case xcodeArchive
        /// Device symbols for an older OS version, when a newer version for the same device is present.
        case olderDeviceSupport
        /// One output base folder under `/private/var/tmp/_bazel_<user>/<32-hex>`.
        case bazelOutputBase
    }

    static func bazelRoot() -> URL {
        CleanupPath.fileURL(URL(fileURLWithPath: "/private/var/tmp/_bazel_\(NSUserName())", isDirectory: true))
    }

    /// Bazel names each workspace's output base with a 32-character lowercase hex digest.
    static func isBazelOutputBaseFolderName(_ name: String) -> Bool {
        name.count == 32 && name.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func xcodeDerivedData(home: URL) -> URL {
        CleanupPath.fileURL(home).appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory)
    }

    static func xcodeArchives(home: URL) -> URL {
        CleanupPath.fileURL(home).appending(path: "Library/Developer/Xcode/Archives", directoryHint: .isDirectory)
    }

    /// Xcode names a project folder `<Project>-<hash>`, with a 28-letter lowercase hash.
    static func isXcodeProjectFolderName(_ name: String) -> Bool {
        guard let dash = name.lastIndex(of: "-"), dash > name.startIndex else { return false }
        let hash = name[name.index(after: dash)...]
        return hash.count == 28 && hash.allSatisfy { ("a"..."z").contains($0) }
    }

    static let hour: TimeInterval = 3_600
    static let day: TimeInterval = 86_400
    static let temporaryRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    static var claudeRoot: URL { temporaryRoot.appending(path: "claude-\(getuid())", directoryHint: .isDirectory) }

    /// Roots where a DerivedData-shaped folder is offered as a whole folder.
    static func derivedDataRoots(home: URL) -> [URL] {
        [temporaryRoot, CleanupPath.fileURL(home).appending(path: "Documents/Codex", directoryHint: .isDirectory)]
    }

    static func codexRoot(_ name: String, home: URL) -> URL {
        CleanupPath.fileURL(home).appending(path: ".codex/\(name)", directoryHint: .isDirectory)
    }

    /// The kind of a folder from its path and layout. Age and activity are checked separately.
    static func kind(of url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     bazelRoot: URL = TemporaryBuildOutput.bazelRoot()) -> Kind? {
        let url = CleanupPath.fileURL(url)
        guard isRealDirectory(url) else { return nil }
        if let day = codexDay(url, home: home) { return day }
        if url.deletingLastPathComponent() == CleanupPath.fileURL(bazelRoot) {
            return isBazelOutputBaseFolderName(url.lastPathComponent) &&
                isRegularFile(url.appending(path: "DO_NOT_BUILD_HERE")) ? .bazelOutputBase : nil
        }
        if url.deletingLastPathComponent() == xcodeDerivedData(home: home) {
            return isXcodeProjectFolderName(url.lastPathComponent) &&
                isRegularFile(url.appending(path: "info.plist")) ? .xcodeProjectBuild : nil
        }
        if DeviceSupportVersion.roots(home: home).map(\.path).contains(url.deletingLastPathComponent().path) {
            return DeviceSupportVersion.isSuperseded(url) ? .olderDeviceSupport : nil
        }
        let archivesComponents = xcodeArchives(home: home).pathComponents
        if url.pathComponents.count == archivesComponents.count + 2,
           url.pathComponents.starts(with: archivesComponents),
           url.lastPathComponent.lowercased().hasSuffix(".xcarchive"),
           isRegularFile(url.appending(path: "Info.plist")) {
            return .xcodeArchive
        }
        let claude = claudeRoot.pathComponents
        let documents = derivedDataRoots(home: home)[1].pathComponents
        if url.pathComponents.starts(with: claude) {
            let rest = url.pathComponents.dropFirst(claude.count)
            if rest.count == 3, rest.last == "scratchpad" { return .scratchpad }
            // Build output that a session left at the top of the Claude folder.
            if rest.count == 1, let bundle = bundleKind(url) { return bundle }
        } else if url.pathComponents.starts(with: documents) {
            // Codex task folders: `<date>/<task>/work/...`.
            let depth = url.pathComponents.count - documents.count
            if (2...6).contains(depth), let bundle = bundleKind(url) { return bundle }
        } else if url.pathComponents.starts(with: temporaryRoot.pathComponents) {
            // Loose bundles: a direct child of /private/tmp, or of one folder in it.
            let depth = url.pathComponents.count - temporaryRoot.pathComponents.count
            if (1...2).contains(depth), let bundle = bundleKind(url) { return bundle }
        }
        let inRoot = derivedDataRoots(home: home).contains { url.pathComponents.count > $0.pathComponents.count &&
            url.pathComponents.starts(with: CleanupPath.fileURL($0).pathComponents) }
        guard inRoot else { return nil }
        if hasDerivedDataLayout(url) { return .derivedData }
        return hasSwiftPackageLayout(url) ? .swiftPackages : nil
    }

    private static func bundleKind(_ url: URL) -> Kind? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".xcresult"), isRegularFile(url.appending(path: "Info.plist")) { return .resultBundle }
        if name.hasSuffix(".app"), isRegularFile(url.appending(path: "Contents/Info.plist")) ||
            isRegularFile(url.appending(path: "Info.plist")) { return .appBundle }
        return nil
    }

    /// `<root>/<yyyy>/<mm>/<dd>` with digits only.
    private static func codexDay(_ url: URL, home: URL) -> Kind? {
        for (name, kind) in [("visualizations", Kind.codexVisualizationDay), ("sessions", .codexSessionDay)] {
            let root = codexRoot(name, home: home).pathComponents
            guard url.pathComponents.starts(with: root) else { continue }
            let rest = Array(url.pathComponents.dropFirst(root.count))
            let digits = rest.count == 3 && zip(rest, [4, 2, 2]).allSatisfy { part, count in
                part.count == count && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber)
            }
            return digits ? kind : nil
        }
        return nil
    }

    /// SwiftPM writes `repositories/` (bare Git mirrors) plus checkouts, manifests or a workspace state.
    static func hasSwiftPackageLayout(_ url: URL) -> Bool {
        guard isRealDirectory(url.appending(path: "repositories")) else { return false }
        return isRegularFile(url.appending(path: "workspace-state.json")) || isRegularFile(url.appending(path: "manifest.pif")) ||
            isRealDirectory(url.appending(path: "manifests"))
    }

    /// Top-level names where Git data is expected for a kind. Git data anywhere else stops the offer.
    static func gitAllowedUnder(_ kind: Kind) -> Set<String> {
        switch kind {
        case .derivedData, .xcodeProjectBuild: ["SourcePackages"]
        case .swiftPackages: ["checkouts", "repositories"]
        default: []
        }
    }

    /// Top-level names where symlinked `.git` entries (verified via `lstat`) are expected for a kind.
    static func allowSymlinkedGitUnder(_ kind: Kind) -> Set<String> {
        kind == .bazelOutputBase ? ["execroot"] : []
    }

    /// `xcodebuild -derivedDataPath` writes `info.plist` and `Build/`, plus caches and logs.
    static func hasDerivedDataLayout(_ url: URL) -> Bool {
        guard isRegularFile(url.appending(path: "info.plist")), isRealDirectory(url.appending(path: "Build")) else { return false }
        return ["Logs", "ModuleCache.noindex", "Index.noindex"].contains { isRealDirectory(url.appending(path: $0)) } ||
            exists(url.appending(path: "SourcePackages"))
    }

    /// The risk for a folder with no change for `idle` seconds, or nil while it is too new to offer.
    static func risk(_ kind: Kind, idle: TimeInterval) -> RiskLevel? {
        switch kind {
        case .derivedData: idle >= day ? .low : (idle >= 6 * hour ? .medium : nil)
        case .resultBundle, .appBundle: idle >= day ? .medium : nil
        // Session notes and results can matter to a resumed session: review only, never automatic.
        case .scratchpad: idle >= 3 * day ? .medium : nil
        case .swiftPackages: idle >= day ? .low : (idle >= 6 * hour ? .medium : nil)
        // Agent evidence: review it for a week, then it is routine.
        case .codexVisualizationDay: idle >= 7 * day ? .low : (idle >= day ? .medium : nil)
        // Transcripts can be resumed or searched: review only, never automatic.
        case .codexSessionDay: idle >= 7 * day ? .medium : nil
        // The compiled-files rule hands a project over after one day. Xcode rebuilds it, but that takes time.
        case .xcodeProjectBuild: idle >= 3 * day ? .low : (idle >= day ? .medium : nil)
        // Bazel output bases hold execution roots and external repos: review after a day, auto-clean after three.
        case .bazelOutputBase: idle >= 3 * day ? .low : (idle >= day ? .medium : nil)
        // Archives hold app binaries and dSYMs for App Store symbolication: review only, never automatic.
        case .xcodeArchive: idle >= day ? .medium : nil
        // Xcode copies the symbols again when a device with that version connects.
        case .olderDeviceSupport: idle >= day ? .low : nil
        }
    }

    static func category(_ kind: Kind) -> CandidateCategory {
        if kind == .xcodeArchive { return .archive }
        return [.scratchpad, .codexVisualizationDay, .codexSessionDay, .olderDeviceSupport].contains(kind) ? .cache : .build
    }

    static func reason(_ kind: Kind, idle: TimeInterval) -> String {
        let age = idle >= 2 * day ? "\(Int(idle / day)) days" : "\(Int(idle / hour)) hours"
        switch kind {
        case .derivedData:
            return "Xcode build folder with no changes for \(age) and no running process. The whole folder is deleted; Xcode builds it again."
        case .resultBundle:
            return "Test result bundle in a temporary folder with no changes for \(age). Keep it if you still need its results."
        case .appBundle:
            return "Built app in a temporary folder with no changes for \(age). It is not running."
        case .scratchpad:
            return "Claude session scratchpad with no changes for \(age). Review it first: it can hold notes or results."
        case .swiftPackages:
            return "Swift package clones and caches with no changes for \(age). SwiftPM downloads them again."
        case .codexVisualizationDay:
            return "One day of Codex screenshots and recordings with no changes for \(age)."
        case .codexSessionDay:
            return "One day of Codex session transcripts with no changes for \(age). You cannot resume these sessions after deletion."
        case .xcodeProjectBuild:
            return "Xcode DerivedData for one project with no changes for \(age). The whole folder is deleted; Xcode builds it again."
        case .xcodeArchive:
            return "Xcode archive with no changes for \(age). Contains the built app and dSYMs for crash symbolication. Keep archives for versions still live on the App Store."
        case .olderDeviceSupport:
            return "Device symbols for an older OS version. A newer version for this device stays. Xcode copies them again if a device with this version connects."
        case .bazelOutputBase:
            return "Bazel output base with no changes for \(age). The whole folder is deleted; Bazel rebuilds it from the workspace."
        }
    }

    private static func info(_ url: URL) -> stat? {
        var value = stat()
        return lstat(url.path, &value) == 0 ? value : nil
    }
    private static func exists(_ url: URL) -> Bool { info(url) != nil }
    private static func isRegularFile(_ url: URL) -> Bool { info(url).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }
    static func isRealDirectory(_ url: URL) -> Bool {
        guard let value = info(url) else { return false }
        return value.st_mode & S_IFMT == S_IFDIR && value.st_uid == getuid()
    }
}
