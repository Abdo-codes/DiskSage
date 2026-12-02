import AppKit
import SwiftUI

struct AuthorizedFoldersSettingsView: View {
    var body: some View {
        Form {
            AuthorizedFoldersSections()
        }
        .formStyle(.grouped)
        .padding(16)
    }
}

struct AuthorizedFoldersSections: View {
    private struct SuggestedFolder: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let url: URL
    }

    @State private var folders: [AuthorizedFolderBookmark] = SandboxBookmarkStore.shared.folders()
    @State private var errorMessage: String?

    private var realHome: URL { AppDistribution.realHomeDirectory() }

    private var suggestions: [SuggestedFolder] {
        [
            SuggestedFolder(id: "developer", title: "~/Developer", subtitle: "Projects, SwiftPM `.build`, `node_modules`, `target`", url: realHome.appending(path: "Developer", directoryHint: .isDirectory)),
            SuggestedFolder(id: "derived-data", title: "Xcode DerivedData", subtitle: "`~/Library/Developer/Xcode/DerivedData`", url: realHome.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory)),
            SuggestedFolder(id: "cargo", title: "Cargo Registry Cache", subtitle: "`~/.cargo/registry`", url: realHome.appending(path: ".cargo/registry", directoryHint: .isDirectory)),
            SuggestedFolder(id: "gradle", title: "Gradle Caches", subtitle: "`~/.gradle/caches`", url: realHome.appending(path: ".gradle/caches", directoryHint: .isDirectory)),
            SuggestedFolder(id: "cocoapods", title: "CocoaPods Cache", subtitle: "`~/Library/Caches/CocoaPods`", url: realHome.appending(path: "Library/Caches/CocoaPods", directoryHint: .isDirectory)),
            SuggestedFolder(id: "npm", title: "npm Cache", subtitle: "`~/.npm/_cacache`", url: realHome.appending(path: ".npm/_cacache", directoryHint: .isDirectory)),
        ]
    }

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DiskSage only scans and cleans inside folders you authorize.")
                    Text("Permissions persist across launches using macOS App Sandbox security-scoped bookmarks.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Choose Folder…", systemImage: "folder.badge.plus") {
                    chooseFolder(startingAt: realHome, allowMultiple: true)
                }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if folders.isEmpty {
                ContentUnavailableView(
                    "No folders authorized",
                    systemImage: "folder.badge.questionmark",
                    description: Text("Choose a projects or cache folder below so DiskSage can scan it.")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } else {
                ForEach(folders) { entry in
                    let entryURL = URL(fileURLWithPath: entry.path, isDirectory: true)
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(DashboardTheme.brandSage)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(KeepRules.displayPath(entryURL, home: realHome))
                                .fontWeight(.medium)
                            Text(entry.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([entryURL])
                        }
                        Button("Remove", role: .destructive) {
                            removeFolder(entry)
                        }
                    }
                }
            }
        } header: {
            Text("Authorized Folders")
        }

        Section {
            ForEach(suggestions) { suggestion in
                let covered = isCovered(suggestion.url)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title)
                        Text(suggestion.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if covered {
                        Label("Authorized", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DashboardTheme.brandSage)
                    } else {
                        Button("Authorize…") {
                            chooseFolder(startingAt: suggestion.url, allowMultiple: false)
                        }
                    }
                }
            }
        } header: {
            Text("Quick Authorize")
        } footer: {
            Text("Quick-authorize opens macOS folder selection at each standard location so you can review and grant access.")
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .diskSageAuthorizedFoldersChanged)) { _ in
            reload()
        }
    }

    private func isCovered(_ url: URL) -> Bool {
        let target = CleanupPath.fileURL(url).path
        return folders.contains { target == $0.path || target.hasPrefix($0.path + "/") }
    }

    private func reload() {
        folders = SandboxBookmarkStore.shared.folders()
    }

    private func removeFolder(_ entry: AuthorizedFolderBookmark) {
        do {
            try SandboxBookmarkStore.shared.remove(id: entry.id)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }

    private func chooseFolder(startingAt directory: URL, allowMultiple: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = allowMultiple
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = directory
        panel.prompt = "Authorize Folder"
        panel.message = "Allow DiskSage to scan and clean disposable build artifacts and caches inside the selected folder."

        let handle: ([URL]) -> Void = { urls in
            var failures: [String] = []
            for url in urls {
                do {
                    try SandboxBookmarkStore.shared.add(url)
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
            reload()
        }

        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, !panel.urls.isEmpty { handle(panel.urls) }
            }
        } else if panel.runModal() == .OK, !panel.urls.isEmpty {
            handle(panel.urls)
        }
    }
}
