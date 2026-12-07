import AppKit
import Darwin
import Foundation

struct CleanupActivity: Sendable {
    var paths: Set<String>
    var commands: Set<String> = []
    var isSandboxed: Bool = false
    static let idle = Self(paths: [])
    private static let xcodeBuildCommands: Set<String> = ["Xcode", "xcodebuild", "sourcekit-lsp", "swift-build", "swift-package"]

    static func capture() throws -> Self {
        #if MAC_APP_STORE
        return captureSandboxed()
        #else
        // A busy developer Mac prints more than 20 MB here, so the default limit is too small.
        let output = try WorktreeGitProcess().execute("/usr/sbin/lsof", ["-nP", "-F0pcn"], outputLimit: WorktreeActivity.lsofOutputLimit)
        guard output.code == 0 else { throw FeatureFailure(message: "Active files could not be checked. Nothing was deleted.") }
        var pid: Int32?, paths = Set<String>(), commands = Set<String>(), rawPaths = Set<Data>()
        for raw in output.data.split(separator: 0) {
            let field = raw.drop(while: { $0 == 10 || $0 == 13 })
            guard let first = field.first else { continue }
            if first == 112 { pid = Int32(String(decoding: field.dropFirst(), as: UTF8.self)) }
            guard pid != getpid() else { continue }
            if first == 99 { commands.insert(String(decoding: field.dropFirst(), as: UTF8.self)) }
            if first == 110, field.dropFirst().first == 47 { rawPaths.insert(Data(field)) }
        }
        // Most processes open the same libraries, so each different path is decoded one time only.
        for raw in rawPaths {
            let decoded = try WorktreeActivity.paths(raw + Data([0]))
            paths.formUnion(decoded.map { CleanupPath.fileURL(URL(fileURLWithPath: $0)).path })
        }
        guard !paths.isEmpty else { throw FeatureFailure(message: "Process activity was unavailable. Nothing was deleted.") }
        // A build between compile steps has no open files in its output folder, but still names it.
        paths.formUnion(try ProcessArgumentPaths.capture())
        return Self(paths: paths, commands: commands)
        #endif
    }

    /// App Sandbox-safe running application check using `NSWorkspace.shared.runningApplications`
    /// without invoking `/usr/sbin/lsof` or inspecting other processes via `proc_pidinfo`.
    static func captureSandboxed(runningApps: [String]? = nil) -> Self {
        var commands = Set<String>()
        if let runningApps {
            for app in runningApps where !app.isEmpty {
                commands.insert(app)
                addMappedCommands(forNameOrBundle: app, into: &commands)
            }
            return Self(paths: [], commands: commands, isSandboxed: true)
        }
        for app in NSWorkspace.shared.runningApplications {
            if let name = app.localizedName, !name.isEmpty {
                commands.insert(name)
                addMappedCommands(forNameOrBundle: name, into: &commands)
            }
            if let exec = app.executableURL?.lastPathComponent, !exec.isEmpty {
                commands.insert(exec)
                addMappedCommands(forNameOrBundle: exec, into: &commands)
            }
            if let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
                addMappedCommands(forNameOrBundle: bundleID, into: &commands)
            }
        }
        return Self(paths: [], commands: commands, isSandboxed: true)
    }

    private static func addMappedCommands(forNameOrBundle identifier: String, into commands: inout Set<String>) {
        let lowered = identifier.lowercased()
        switch lowered {
        case "com.apple.dt.xcode", "xcode":
            commands.formUnion(xcodeBuildCommands)
        case "com.apple.iphonesimulator", "simulator":
            commands.insert("Simulator")
        case "com.microsoft.vscode", "visual studio code", "electron", "code":
            commands.insert("Code")
        case "com.todesktop.230313mzl4w4u92", "cursor":
            commands.insert("Cursor")
        case "com.exafunction.windsurf", "windsurf":
            commands.insert("Windsurf")
        case "com.anthropic.claudefordesktop", "claude":
            commands.insert("Claude")
        case "com.tinyspeck.slackmacgap", "slack":
            commands.insert("Slack")
        case "com.hnc.discord", "discord":
            commands.insert("Discord")
        case "com.postmanlabs.mac", "postman":
            commands.insert("Postman")
        case "com.google.chrome", "google chrome":
            commands.insert("Google Chrome")
        default:
            if lowered.hasPrefix("com.apple.dt.xcode") || lowered.hasPrefix("xcode-") {
                commands.formUnion(xcodeBuildCommands)
            }
        }
    }

    func contains(_ root: URL, rule: GeneratedCleanupRule? = nil) -> Bool {
        let path = CleanupPath.fileURL(root).path
        if paths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { return true }
        if isSandboxed, !commands.isDisjoint(with: Self.xcodeBuildCommands) {
            if rule == .buildArtifacts || rule == .swiftPMArchives { return true }
            if rule == nil, Self.isXcodeOrSwiftBuildPath(root) { return true }
        }
        if rule == .goBuild || rule == .goDownloads {
            return !commands.isDisjoint(with: ["go", "compile", "link", "gopls"])
        }
        if rule == .browserCache {
            let canonical = CleanupPath.fileURL(root)
            let appFolder = canonical.deletingLastPathComponent().lastPathComponent
            if GeneratedCleanupScope.apps.contains(appFolder),
               commands.contains(where: { $0.caseInsensitiveCompare(appFolder) == .orderedSame }) {
                return true
            }
            let chromeRoot = canonical.deletingLastPathComponent().deletingLastPathComponent()
            if chromeRoot.lastPathComponent == "Chrome",
               chromeRoot.deletingLastPathComponent().lastPathComponent == "Google",
               commands.contains(where: { $0.caseInsensitiveCompare("Google Chrome") == .orderedSame }) {
                return true
            }
        }
        return false
    }

    private static func isXcodeOrSwiftBuildPath(_ url: URL) -> Bool {
        let canonical = CleanupPath.fileURL(url)
        let components = canonical.pathComponents.map { $0.lowercased() }
        let containsSequence: ([String]) -> Bool = { needle in
            guard components.count >= needle.count else { return false }
            return (0...(components.count - needle.count)).contains { start in
                Array(components[start..<(start + needle.count)]) == needle
            }
        }
        if containsSequence(["library", "developer", "xcode"])
            || containsSequence(["library", "caches", "org.swift.swiftpm"]) {
            return true
        }
        if GeneratedCleanupScope.isBuildDirectory(canonical) {
            return true
        }
        if components.contains(where: { $0 == "deriveddata" || $0 == "derived-data" || $0 == ".build" || $0.hasPrefix(".build-") }) {
            return true
        }
        let lastLower = canonical.lastPathComponent.lowercased()
        if [".xcresult", ".app", ".xcarchive"].contains(where: { lastLower.hasSuffix($0) }) {
            return true
        }
        return TemporaryBuildOutput.hasSwiftPackageLayout(canonical)
    }

    func requireIdle(_ root: URL, rule: GeneratedCleanupRule? = nil) throws {
        guard !contains(root, rule: rule) else {
            throw FeatureFailure(message: "The folder is in use. Close its apps or builds and scan again.")
        }
    }
}
