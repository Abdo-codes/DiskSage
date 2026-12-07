import Darwin
import Foundation

/// Checks a Bazel output base's `README` (`WORKSPACE: /...`) to see if its source workspace still
/// exists on disk, and checks `server/server.pid.txt` via `kill(pid, 0)` to see if a Bazel server
/// is alive.
enum BazelWorkspaceStatus: Equatable, Sendable {
    case present(String)
    case missing(String)
    case unknown

    var isMissing: Bool {
        if case .missing = self { return true }
        return false
    }

    static func check(outputBase: URL) -> Self {
        let readme = outputBase.appending(path: "README")
        var info = stat()
        guard lstat(readme.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 1_048_576,
              let data = FileManager.default.contents(atPath: readme.path),
              let content = String(data: data, encoding: .utf8) else { return .unknown }
        let firstLine = String(content.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline).first ?? "")
        let prefix = "WORKSPACE: "
        guard firstLine.hasPrefix(prefix) else { return .unknown }
        let path = String(firstLine.dropFirst(prefix.count))
        guard path.hasPrefix("/") else { return .unknown }

        // If the workspace lives on an external drive that isn't mounted, treat it as unknown rather than missing.
        if path.hasPrefix("/Volumes/") {
            let parts = URL(fileURLWithPath: path).pathComponents
            if parts.count >= 3 {
                let mount = "/" + parts[1...2].joined(separator: "/")
                var mountInfo = stat()
                if lstat(mount, &mountInfo) != 0 { return .unknown }
            }
        }
        var wsInfo = stat()
        if lstat(path, &wsInfo) == 0 { return .present(path) }
        if errno == ENOENT { return .missing(path) }
        return .unknown
    }

    /// True if `server/server.pid.txt` exists or probing it fails for any reason other than `ENOENT`
    /// (used under App Sandbox where Seatbelt blocks `kill(pid, 0)` with `EPERM`).
    static func hasServerPIDFile(outputBase: URL) -> Bool {
        let pidFile = outputBase.appending(path: "server/server.pid.txt")
        var info = stat()
        return lstat(pidFile.path, &info) == 0 || errno != ENOENT
    }

    /// True if a live Bazel server process holds this output base, or if `server.pid.txt` exists
    /// and cannot be safely parsed (fail closed to protect an active or indeterminate server).
    static func isServerRunning(outputBase: URL) -> Bool {
        let pidFile = outputBase.appending(path: "server/server.pid.txt")
        var info = stat()
        if lstat(pidFile.path, &info) != 0 {
            return errno != ENOENT
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 64,
              let data = FileManager.default.contents(atPath: pidFile.path),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = pid_t(text), pid > 0 else {
            return true
        }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
