import Darwin
import Foundation

/// Build-channel capabilities and paths distinguishing the Direct / Homebrew build
/// from the sandboxed Mac App Store (`MAC_APP_STORE`) build.
enum AppDistribution: Sendable {
    #if MAC_APP_STORE
    static let isMacAppStore = true
    #else
    static let isMacAppStore = false
    #endif

    static let defaultAutomaticCleanupEnabled = !isMacAppStore
    static let movesDeletedItemsToTrash = isMacAppStore
    static let supportsMCP = !isMacAppStore
    static let supportsCLISymlink = !isMacAppStore
    static let supportsWorktrees = !isMacAppStore
    static let supportsSimulators = !isMacAppStore
    static let supportsExternalSubprocesses = !isMacAppStore

    static var supportedProviders: [AgentProvider] {
        isMacAppStore ? [.apple] : AgentProvider.allCases
    }

    static var defaultAgentProvider: AgentProvider {
        isMacAppStore ? .apple : .codex
    }

    /// Returns the user's real home directory outside the App Sandbox container when available.
    /// Inside App Sandbox, `FileManager.default.homeDirectoryForCurrentUser` resolves to the app's
    /// container directory (`~/Library/Containers/<bundle-id>/Data`), whereas user-granted folders
    /// and display paths live under the real user home (`/Users/<name>`).
    static func realHomeDirectory(fallback: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        guard isMacAppStore else { return CleanupPath.fileURL(fallback) }
        var size = sysconf(_SC_GETPW_R_SIZE_MAX)
        if size <= 0 { size = 4_096 }
        var buffer = [CChar](repeating: 0, count: size)
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let status = buffer.withUnsafeMutableBufferPointer { raw in
            getpwuid_r(getuid(), &pwd, raw.baseAddress, raw.count, &result)
        }
        if status == 0, let entry = result, let dir = entry.pointee.pw_dir {
            let path = String(cString: dir)
            if path.hasPrefix("/") {
                return CleanupPath.fileURL(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        return CleanupPath.fileURL(fallback)
    }
}

extension Notification.Name {
    static let diskSageAuthorizedFoldersChanged = Self("DiskSage.authorizedFoldersChanged")
}
