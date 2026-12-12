import Darwin
import Foundation

/// One walk over a folder: its allocated size, its newest change, and a check
/// for Git data. The walk never follows symbolic links.
struct FolderSurvey: Sendable {
    struct DirectoryTimestampSnapshot: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let modifiedSec: Int
        let modifiedNSec: Int
        let changedSec: Int
        let changedNSec: Int
        let bornSec: Int
        let bornNSec: Int

        init?(url: URL) {
            var info = stat()
            guard lstat(CleanupPath.fileURL(url).path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            self.init(info)
        }

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            modifiedSec = info.st_mtimespec.tv_sec
            modifiedNSec = info.st_mtimespec.tv_nsec
            changedSec = info.st_ctimespec.tv_sec
            changedNSec = info.st_ctimespec.tv_nsec
            bornSec = info.st_birthtimespec.tv_sec
            bornNSec = info.st_birthtimespec.tv_nsec
        }

        func matches(_ info: stat) -> Bool {
            (info.st_mode & S_IFMT) == S_IFDIR && Self(info) == self
        }
    }

    let bytes: Int64
    let newestChange: Date
    /// Allocated bytes of video files. Agent folders can hold the only copy of a recording.
    var mediaBytes: Int64 = 0
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "mkv", "webm", "avi"]

    func idle(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(newestChange)) }

    /// - Parameter gitAllowedUnder: top-level child names where Git data is expected,
    ///   such as SwiftPM clones in a DerivedData `SourcePackages` folder.
    ///   Git data anywhere else fails the survey, because it can be someone's work.
    ///   Pass nil to read only size and dates.
    /// - Parameter allowSymlinkedGitUnder: top-level child names where a symlinked `.git` entry
    ///   (verified via `lstat`, never dereferenced) is expected, such as Bazel's `execroot/<repo>/.git`.
    ///   Real `.git` directories/files and bare `HEAD` repositories are still refused.
    /// - Parameter ignoringDirectoryTimestamps: expected post-cleanup identity/timestamp snapshots
    ///   for real subdirectories strictly inside `root` whose own directory inode timestamps are
    ///   excluded only while their `(dev, ino, mtime, ctime, birthtime)` remain unchanged;
    ///   locked flags, symlinks, subsequent mutations, and all descendants are still inspected.
    static func read(_ root: URL, gitAllowedUnder: Set<String>? = [], allowSymlinkedGitUnder: Set<String> = [],
                     maximumEntries: Int = 1_000_000,
                     ignoringDirectoryTimestamps: [String: DirectoryTimestampSnapshot] = [:],
                     acceptsChangeDate: (Date) -> Bool = { _ in true }) throws -> Self {
        let root = CleanupPath.fileURL(root)
        let rootPath = root.path.precomposedStringWithCanonicalMapping
        let ignoredDirectories = Dictionary(ignoringDirectoryTimestamps.map { key, value in
            (CleanupPath.fileURL(URL(fileURLWithPath: key)).path.precomposedStringWithCanonicalMapping, value)
        }) { _, latest in latest }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey]
        var newest = try inspectedEntry(of: root).date ?? Date(timeIntervalSince1970: 0)
        // An ineligible timestamp can only get newer as the walk continues.
        guard acceptsChangeDate(newest) else { throw FeatureFailure(message: "Folder changed too recently.") }
        let rootDepth = root.pathComponents.count
        let keySet = Set(keys)
        var failed = false
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
            errorHandler: { _, _ in failed = true; return false }) else {
            throw FeatureFailure(message: "The folder could not be read.")
        }
        var tally = ReclaimableSize.Tally(), media: Int64 = 0, count = 0
        for case let url as URL in walker {
            try Task.checkCancellation()
            count += 1
            guard count <= maximumEntries else { throw FeatureFailure(message: "The folder is too large to check safely.") }
            // A dangling link has no values; its own times still come from lstat below.
            let values = (try? url.resourceValues(forKeys: keySet)) ?? URLResourceValues()
            var expectedSnapshot: DirectoryTimestampSnapshot?
            if !ignoredDirectories.isEmpty {
                let canonicalPath = CleanupPath.fileURL(url).path.precomposedStringWithCanonicalMapping
                if canonicalPath != rootPath { expectedSnapshot = ignoredDirectories[canonicalPath] }
            }
            let entry = try inspectedEntry(of: url, ignoringExpectedSnapshot: expectedSnapshot)
            if let changeDate = entry.date, changeDate > newest {
                guard acceptsChangeDate(changeDate) else { throw FeatureFailure(message: "Folder changed too recently.") }
                newest = changeDate
            }
            let parts = url.pathComponents.dropFirst(rootDepth)
            let symlinkedDotGitAllowed = entry.isSymlink && url.lastPathComponent.lowercased() == ".git" &&
                (parts.first.map(allowSymlinkedGitUnder.contains) ?? false)
            if let allowed = gitAllowedUnder, !symlinkedDotGitAllowed, isGitData(url, values: values),
               !(parts.first.map(allowed.contains) ?? false) {
                throw FeatureFailure(message: "The folder contains Git data. Review it with Git Worktrees instead.")
            }
            if values.isRegularFile == true {
                let entry = tally.add(path: url.path)
                if videoExtensions.contains(url.pathExtension.lowercased()) {
                    media += entry?.allocated ?? Int64(values.totalFileAllocatedSize ?? 0)
                }
            }
        }
        guard !failed else { throw FeatureFailure(message: "Some files in the folder could not be read.") }
        return Self(bytes: tally.total, newestChange: newest, mediaBytes: media)
    }

    private static func isGitData(_ url: URL, values: URLResourceValues) -> Bool {
        if url.lastPathComponent.lowercased() == ".git" { return true }
        guard url.lastPathComponent == "HEAD", values.isRegularFile == true else { return false }
        let parent = url.deletingLastPathComponent()
        let manager = FileManager.default
        return manager.fileExists(atPath: parent.appending(path: "objects").path) ||
            manager.fileExists(atPath: parent.appending(path: "commondir").path) ||
            manager.fileExists(atPath: parent.appending(path: "gitdir").path)
    }

    /// The latest of the content, status and birth times of the item itself (links are not followed)
    /// plus whether `lstat` reported a symbolic link. Timestamp `nil` means `ignoringExpectedSnapshot`
    /// matched the non-symlinked directory's current `lstat`.
    private static func inspectedEntry(of url: URL, ignoringExpectedSnapshot expected: DirectoryTimestampSnapshot? = nil) throws -> (date: Date?, isSymlink: Bool) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw FeatureFailure(message: "A change date could not be read.") }
        // A locked file cannot be deleted, and someone locked it on purpose.
        guard info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw FeatureFailure(message: "The folder contains a locked file. DiskSage keeps it.")
        }
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        if let expected, expected.matches(info) {
            return (nil, isSymlink)
        }
        let seconds = [info.st_mtimespec, info.st_ctimespec, info.st_birthtimespec]
            .map { Double($0.tv_sec) + Double($0.tv_nsec) / 1e9 }.max() ?? 0
        return (Date(timeIntervalSince1970: seconds), isSymlink)
    }
}
