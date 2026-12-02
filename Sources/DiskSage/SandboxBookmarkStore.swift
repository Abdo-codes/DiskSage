import Darwin
import Foundation

struct AuthorizedFolderBookmark: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var path: String
    var bookmarkData: Data
    var addedAt: Date

    init(id: UUID = UUID(), path: String, bookmarkData: Data, addedAt: Date = Date()) {
        self.id = id
        self.path = path
        self.bookmarkData = bookmarkData
        self.addedAt = addedAt
    }
}

/// Persists user-selected folder security-scoped bookmarks inside the app's container
/// and balances `startAccessingSecurityScopedResource` / `stopAccessingSecurityScopedResource`.
final class SandboxBookmarkStore: @unchecked Sendable {
    typealias CreateBookmark = @Sendable (URL) throws -> Data
    typealias ResolveBookmark = @Sendable (Data) throws -> (url: URL, isStale: Bool)
    typealias StartAccess = @Sendable (URL) -> Bool
    typealias StopAccess = @Sendable (URL) -> Void

    static let shared = SandboxBookmarkStore()

    static let defaultCreateBookmark: CreateBookmark = { url in
        #if MAC_APP_STORE
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    static let defaultResolveBookmark: ResolveBookmark = { data in
        var isStale = false
        #if MAC_APP_STORE
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &isStale)
        #else
        let url = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &isStale)
        #endif
        return (url, isStale)
    }

    static let defaultStartAccess: StartAccess = { $0.startAccessingSecurityScopedResource() }
    static let defaultStopAccess: StopAccess = { $0.stopAccessingSecurityScopedResource() }

    private let fileURL: URL
    private let createBookmark: CreateBookmark
    private let resolveBookmark: ResolveBookmark
    private let startAccess: StartAccess
    private let stopAccess: StopAccess
    private let notifyChanges: Bool
    private let lock = NSLock()

    init(
        fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/DiskSage/authorized-folders.json"),
        createBookmark: @escaping CreateBookmark = defaultCreateBookmark,
        resolveBookmark: @escaping ResolveBookmark = defaultResolveBookmark,
        startAccess: @escaping StartAccess = defaultStartAccess,
        stopAccess: @escaping StopAccess = defaultStopAccess,
        notifyChanges: Bool = true
    ) {
        self.fileURL = fileURL
        self.createBookmark = createBookmark
        self.resolveBookmark = resolveBookmark
        self.startAccess = startAccess
        self.stopAccess = stopAccess
        self.notifyChanges = notifyChanges
    }

    func folders() -> [AuthorizedFolderBookmark] {
        lock.withLock {
            ((try? load()) ?? []).sorted { $0.path < $1.path }
        }
    }

    @discardableResult
    func add(_ url: URL) throws -> AuthorizedFolderBookmark {
        let canonical = try validatedFolderURL(url)
        let bookmark = try createBookmark(url)
        let entry = AuthorizedFolderBookmark(path: canonical.path, bookmarkData: bookmark)
        try lock.withLock {
            var items = try load()
            items.removeAll { $0.path == canonical.path }
            items.append(entry)
            items.sort { $0.path < $1.path }
            try write(items)
        }
        postChangedNotificationIfNeeded()
        return entry
    }

    func remove(id: UUID) throws {
        try lock.withLock {
            var items = try load()
            let before = items.count
            items.removeAll { $0.id == id }
            if items.count != before {
                try write(items)
            }
        }
        postChangedNotificationIfNeeded()
    }

    func remove(path: String) throws {
        let canonicalPath = CleanupPath.fileURL(URL(fileURLWithPath: path, isDirectory: true)).path
        try lock.withLock {
            var items = try load()
            let before = items.count
            items.removeAll { $0.path == canonicalPath }
            if items.count != before {
                try write(items)
            }
        }
        postChangedNotificationIfNeeded()
    }

    func withActiveAccess<T>(_ body: ([URL]) throws -> T) throws -> T {
        let resolved = resolveAllAndRefreshStale()
        var started: [URL] = []
        started.reserveCapacity(resolved.count)
        defer {
            for url in started.reversed() {
                stopAccess(url)
            }
        }
        var accessible: [URL] = []
        var seenPaths = Set<String>()
        for url in resolved {
            if startAccess(url) {
                started.append(url)
            }
            let canonical = CleanupPath.fileURL(url)
            if seenPaths.insert(canonical.path).inserted {
                accessible.append(canonical)
            }
        }
        return try body(accessible)
    }

    func withActiveAccess<T>(_ body: ([URL]) async throws -> T) async throws -> T {
        let resolved = resolveAllAndRefreshStale()
        var started: [URL] = []
        started.reserveCapacity(resolved.count)
        defer {
            for url in started.reversed() {
                stopAccess(url)
            }
        }
        var accessible: [URL] = []
        var seenPaths = Set<String>()
        for url in resolved {
            if startAccess(url) {
                started.append(url)
            }
            let canonical = CleanupPath.fileURL(url)
            if seenPaths.insert(canonical.path).inserted {
                accessible.append(canonical)
            }
        }
        return try await body(accessible)
    }

    func withAccess<T>(to targetURL: URL, _ body: (URL) throws -> T) throws -> T {
        let target = CleanupPath.fileURL(targetURL).path
        let entries = folders()
        let matching = entries
            .filter { target == $0.path || target.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        guard let entry = matching else {
            throw FeatureFailure(message: "This folder is outside your authorized folders. Authorize it in Settings → Folders first.")
        }
        let resolved = try resolveAndRefresh(entry: entry)
        let canonicalResolved = CleanupPath.fileURL(resolved)
        guard target == canonicalResolved.path || target.hasPrefix(canonicalResolved.path + "/") else {
            throw FeatureFailure(message: "The authorized folder moved or changed. Re-authorize it in Settings → Folders.")
        }
        var startedURL: URL?
        if startAccess(resolved) {
            startedURL = resolved
        }
        defer {
            if let startedURL {
                stopAccess(startedURL)
            }
        }
        return try body(canonicalResolved)
    }

    static func makeBookmark(for url: URL) throws -> Data {
        try defaultCreateBookmark(url)
    }

    static func withBookmarkAccess<T>(
        _ bookmarkData: Data,
        resolveBookmark: ResolveBookmark = defaultResolveBookmark,
        startAccess: StartAccess = defaultStartAccess,
        stopAccess: StopAccess = defaultStopAccess,
        _ body: (URL) throws -> T
    ) throws -> T {
        let (resolved, _) = try resolveBookmark(bookmarkData)
        var startedURL: URL?
        if startAccess(resolved) {
            startedURL = resolved
        }
        defer {
            if let startedURL {
                stopAccess(startedURL)
            }
        }
        return try body(CleanupPath.fileURL(resolved))
    }

    // MARK: - Private

    private func validatedFolderURL(_ url: URL) throws -> URL {
        guard url.isFileURL, url.host == nil || url.host == "localhost" else {
            throw FeatureFailure(message: "Choose a local folder.")
        }
        let canonical = CleanupPath.fileURL(url)
        let lowered = canonical.path.lowercased()
        let exactBlocked: Set<String> = ["/", "/users", "/volumes", "/private", "/private/var"]
        let prefixBlocked = [
            "/system", "/library", "/applications", "/usr", "/bin", "/sbin", "/etc", "/dev",
            "/private/etc", "/private/var/db", "/private/var/run", "/private/var/root",
            "/private/var/log", "/private/var/vm"
        ]
        guard !exactBlocked.contains(lowered),
              !(canonical.pathComponents.count == 3 && lowered.hasPrefix("/volumes/")),
              !prefixBlocked.contains(where: { lowered == $0 || lowered.hasPrefix($0 + "/") }),
              !canonical.pathComponents.contains(".git") else {
            throw FeatureFailure(message: "Choose a developer, cache, or project folder outside system directories.")
        }
        guard TemporaryBuildOutput.isRealDirectory(canonical) else {
            throw FeatureFailure(message: "The selected folder does not exist or is a symbolic link.")
        }
        return canonical
    }

    private func resolveAllAndRefreshStale() -> [URL] {
        let entries = folders()
        var urls: [URL] = []
        urls.reserveCapacity(entries.count)
        for entry in entries {
            guard let resolved = try? resolveAndRefresh(entry: entry) else { continue }
            urls.append(resolved)
        }
        return urls
    }

    private func resolveAndRefresh(entry: AuthorizedFolderBookmark) throws -> URL {
        let (resolved, isStale) = try resolveBookmark(entry.bookmarkData)
        if isStale {
            var startedForRefresh: URL?
            if startAccess(resolved) {
                startedForRefresh = resolved
            }
            defer {
                if let startedForRefresh {
                    stopAccess(startedForRefresh)
                }
            }
            if let refreshed = try? createBookmark(resolved) {
                lock.withLock {
                    if var items = try? load(),
                       let idx = items.firstIndex(where: { $0.id == entry.id }) {
                        items[idx].bookmarkData = refreshed
                        items[idx].path = CleanupPath.fileURL(resolved).path
                        try? write(items)
                    }
                }
            }
        }
        return resolved
    }

    private func postChangedNotificationIfNeeded() {
        guard notifyChanges else { return }
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .diskSageAuthorizedFoldersChanged, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .diskSageAuthorizedFoldersChanged, object: nil)
            }
        }
    }

    private func load() throws -> [AuthorizedFolderBookmark] {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw FeatureFailure(message: "Authorized folders list could not be read.")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0, info.st_size < 32_000_000 else {
            throw FeatureFailure(message: "Authorized folders file is symlinked or exceeds its safety limit.")
        }
        return try JSONDecoder().decode([AuthorizedFolderBookmark].self, from: Data(contentsOf: fileURL))
    }

    private func write(_ items: [AuthorizedFolderBookmark]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(items)
        try data.write(to: fileURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
