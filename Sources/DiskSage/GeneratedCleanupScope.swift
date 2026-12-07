import Foundation

enum GeneratedCleanupScope {
    static let apps = ["Claude", "Code", "Cursor", "Windsurf", "Antigravity", "Slack", "Paper", "Spark Desktop", "Discord", "Postman", "Granola"]
    static let cacheNames = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"]
    private static let vsCodeApps: Set<String> = ["Code", "Cursor", "Windsurf", "Antigravity"]

    static func fixedLocations(home: URL) -> [(URL, String, GeneratedCleanupRule)] {
        var values: [(URL, String, GeneratedCleanupRule)] = [
            (home.appending(path: "Library/Developer/Xcode/DerivedData"), "Xcode generated files", .buildArtifacts),
            (URL(fileURLWithPath: "/private/var/tmp/_bazel_\(NSUserName())"), "Bazel generated files", .buildArtifacts),
            (home.appending(path: ".npm/_cacache"), "npm package downloads", .npmContent),
            (home.appending(path: ".cache/firebase-mcp-npm/_cacache"), "Firebase CLI package downloads", .npmContent),
            (home.appending(path: "Library/Caches/go-build"), "Go compiled objects", .goBuild),
            (home.appending(path: "go/pkg/mod/cache/download"), "Go package downloads", .goDownloads),
            (home.appending(path: "Library/Caches/org.swift.swiftpm/artifacts"), "SwiftPM binary downloads", .swiftPMArchives),
            (URL(fileURLWithPath: "/private/var/tmp/_bazel_\(NSUserName())/cache/repos/v1/content_addressable/sha256"),
             "Bazel repository downloads", .bazelArchives)
        ]
        for app in apps {
            var names = cacheNames
            if vsCodeApps.contains(app) { names += ["CachedData", "CachedExtensionVSIXs"] }
            for name in names {
                values.append((home.appending(path: "Library/Application Support/\(app)/\(name)"), "\(app) · \(name)", .browserCache))
            }
        }
        values += chromeCacheLocations(home: home)
        return values.map { (CleanupPath.fileURL($0.0), $0.1, $0.2) }
    }

    private static func chromeCacheLocations(home: URL) -> [(URL, String, GeneratedCleanupRule)] {
        let chromeRoot = CleanupPath.fileURL(home).appending(path: "Library/Caches/Google/Chrome", directoryHint: .isDirectory)
        guard TemporaryBuildOutput.isRealDirectory(chromeRoot),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: chromeRoot, includingPropertiesForKeys: nil, options: []
              ) else { return [] }
        let profiles = children.filter { url in
            let name = url.lastPathComponent
            let suffix = name.dropFirst("Profile ".count)
            let isProfile = ["Default", "Guest Profile", "System Profile"].contains(name) ||
                (name.hasPrefix("Profile ") && !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber })
            return isProfile && TemporaryBuildOutput.isRealDirectory(url)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var values: [(URL, String, GeneratedCleanupRule)] = []
        for profile in profiles {
            let profileName = profile.lastPathComponent
            for cacheName in ["Cache", "Code Cache"] {
                values.append((profile.appending(path: cacheName, directoryHint: .isDirectory),
                               "Chrome (\(profileName)) · \(cacheName)", .browserCache))
            }
        }
        return values
    }

    static func discoveryRoots(home: URL, miseEnv: MiseProjectDiscovery.Environment? = nil) -> [URL] {
        let home = CleanupPath.fileURL(home)
        let builtIn = [
            home.appending(path: "Developer"),
            home.appending(path: "Documents/Codex"),
            home.appending(path: ".codex/visualizations"),
            URL(fileURLWithPath: "/private/tmp"),
        ]
        let extra = ProjectCacheRulesLoader.extraRoots(home: home)
        let miseRoots = MiseProjectDiscovery.projectRoots(home: home, env: miseEnv)
        return MiseProjectDiscovery.uniqueSorted(builtIn + extra + miseRoots)
    }

    static func rule(for url: URL, home: URL = AppDistribution.realHomeDirectory(),
                     miseEnv: MiseProjectDiscovery.Environment? = nil,
                     authorizedRoots: [URL]? = nil) -> GeneratedCleanupRule? {
        let root = CleanupPath.fileURL(url), home = CleanupPath.fileURL(home)
        if let fixed = fixedLocations(home: home).first(where: { $0.0 == root }) { return fixed.2 }
        guard !root.pathComponents.contains(where: GeneratedCleanupPolicy.protected),
              isBuildDirectory(root) else { return nil }
        if let authorizedRoots {
            let inAuthorizedRoot = authorizedRoots.map(CleanupPath.fileURL).contains {
                root.path == $0.path || root.path.hasPrefix($0.path + "/")
            }
            return inAuthorizedRoot ? .buildArtifacts : nil
        }
        guard discoveryRoots(home: home, miseEnv: miseEnv).contains(where: { root.path.hasPrefix($0.path + "/") }) else {
            return nil
        }
        return .buildArtifacts
    }

    static func isBuildDirectory(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if GeneratedCleanupPolicy.compilerCaches.contains(name) || name == ".build" || name.hasPrefix(".build-") ||
            ["DerivedData", "derived-data"].contains(name) { return true }
        // Ad-hoc derived-data names are accepted only with a real Xcode output marker.
        let markers = ["Build/Intermediates.noindex", "Build/Products", "SDKExplicitPrecompiledModules"]
        return markers.contains { marker in
            let path = url.appending(path: marker)
            let values = try? path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }
}
