import SwiftUI

struct WorktreeConfirmationView: View {
    let preview: WorktreePreview
    var error: String?
    var confirm: (Bool, Bool) -> Void
    var dismiss: () -> Void
    @State private var acknowledgeLoss = false
    private var protection: Bool { preview.protectionChange == false }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(protection ? "Remove DiskSage protection?" : "Delete selected worktrees?", systemImage: protection ? "lock.open" : "trash")
                .font(.title2.bold())
            if protection {
                Text("This allows future manual review. It does not delete files.")
            } else {
                Text("Selected folders: \(preview.items.count) · \(preview.estimatedBytes.diskSize) estimated")
                    .font(.title3).monospacedDigit()
                Text("The selected checkout folders and everything inside them will be deleted. Branches in the main repository stay.")
                if !preview.requiresExtraAcknowledgement {
                    Label("No unsaved source or unretained work found.", systemImage: "checkmark.shield").foregroundStyle(.secondary)
                }
            }
            if let total = preview.quickReviewTotal, total > preview.items.count {
                Text("Reviewing \(preview.items.count) of \(total) unchanged worktrees.").font(.caption).foregroundStyle(.secondary)
            }
            WorktreeConfirmationItems(items: preview.items, protection: protection)
            if !protection && preview.requiresExtraAcknowledgement {
                Label("Review all selected folders. Local files and recovery data may be lost permanently.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Toggle("Delete all folder contents, including unsaved and ignored files, and any local Git data at risk.", isOn: $acknowledgeLoss)
            }
            if !protection {
                Text("Close editors and builds using these folders. DiskSage rechecks the exact files, branches and known activity before deleting.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button(protection ? "Remove Protection" : (preview.requiresExtraAcknowledgement ? "Delete Including Unsaved Data" : "Delete Worktrees"), role: .destructive) {
                    confirm(preview.requiresIgnoredApproval, preview.requiresDiscardApproval)
                }.buttonStyle(.borderedProminent).tint(protection ? Color.accentColor : Color.red)
                    .disabled(!protection && preview.requiresExtraAcknowledgement && !acknowledgeLoss)
            }
        }.padding(24).frame(width: 660)
    }
}

private struct WorktreeConfirmationItems: View {
    let items: [WorktreeInspection]
    let protection: Bool
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(URL(fileURLWithPath: item.worktree.path).lastPathComponent).fontWeight(.medium)
                            Spacer()
                            Text(item.estimatedBytes.diskSize).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Text(item.worktree.path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        DisclosureGroup("Details") {
                            if let branch = item.worktree.branch { Text("Keep \(branch)").font(.caption.monospaced()).textSelection(.enabled) }
                            Text("HEAD \(item.worktree.head)").font(.caption.monospaced()).textSelection(.enabled)
                            if !protection && !item.isDisposable {
                                if item.requiresDiscardApproval { WorktreeDiscardReviewView(item: item) }
                                if item.hasIgnoredFiles { WorktreeIgnoredFilesView(item: item) }
                            } else {
                                Text("Generated caches and temporary agent markers are included. Branches remain in the main repository.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !protection && !item.isDisposable {
                            ForEach(Array(Set(item.cleanupConcerns ?? [])).sorted(), id: \.self) { concern in Text(concern).font(.callout).foregroundStyle(.orange) }
                            ForEach(Array(item.discardReasons.enumerated()), id: \.offset) { _, reason in
                                Text(verbatim: reason).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                            }
                            WorktreeLossPaths(item: item)
                        }
                    }
                    Divider()
                }
            }
        }.frame(minHeight: 100, idealHeight: 280, maxHeight: 280)
    }
}

/// Keep local paths visible without opening Details. Only long lists of generated
/// output are shortened, so one build cache cannot bury the next checkout.
private struct WorktreeLossPaths: View {
    let item: WorktreeInspection

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            group("Staged", paths: item.staged)
            group("Modified", paths: item.modified)
            group("Conflicted", paths: item.conflicted)
            localFilesFirst("Untracked paths", item.untracked)
            if let files = item.ignoredFiles, !files.isEmpty {
                localFilesFirst("Ignored", files.lazy.map(\.path))
            } else if item.hasIgnoredFiles {
                localFilesFirst("Ignored paths", item.ignored)
                Text("Individual ignored files may be missing from this list.").font(.caption).foregroundStyle(.orange)
            }
            if item.untracked.contains(where: { $0.hasSuffix("/") }) ||
                (item.ignoredFiles?.isEmpty != false && item.ignored.contains(where: { $0.hasSuffix("/") })) {
                Text("Each folder path includes everything inside it.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func localFilesFirst(_ title: String, _ paths: some Sequence<String>) -> some View {
        let grouped = Dictionary(grouping: paths, by: WorktreeValuePolicy.isGenerated)
        return group(title, paths: grouped[false] ?? [], generated: grouped[true] ?? [])
    }

    @ViewBuilder
    private func group(_ title: String, paths: [String], generated: [String] = []) -> some View {
        let count = paths.count + generated.count
        if count > 0 {
            let visible = generated.count > 3 ? 1 : generated.count
            HStack(alignment: .top, spacing: 12) {
                Text("\(title) (\(count))")
                    .font(.callout.weight(.medium)).monospacedDigit()
                    .frame(width: 132, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    pathList(paths[...])
                    pathList(generated.prefix(visible))
                    if generated.count > visible {
                        DisclosureGroup("\(generated.count - visible) more generated paths") {
                            pathList(generated.dropFirst(visible))
                        }.font(.callout)
                    }
                }
            }
        }
    }

    private func pathList(_ paths: ArraySlice<String>) -> some View {
        LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(paths.indices, id: \.self) { index in
                Text(verbatim: paths[index]).font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }
}
