import SwiftUI

extension CleanupCandidate {
    var deletionScope: LocalizedStringResource {
        if AppDistribution.movesDeletedItemsToTrash {
            switch deletionMode {
            case .item: return "Moves this item and everything inside it to the Trash."
            case .contents: return "Moves the contents to the Trash; keeps the parent folder."
            case .generatedFiles: return "Moves only verified generated files from this scan to the Trash. Source, test evidence, installed tool bundles, and the parent folder stay."
            case .projectCache: return "Moves this project cache folder to the Trash after re-checking that it holds no nested Git repositories or active apps."
            case .simulatorDevices, .simulatorDevice, .simulatorRuntime, .toolCommand:
                return "Not available in the Mac App Store version."
            }
        }
        switch deletionMode {
        case .item: return "Deletes this item and everything inside it."
        case .contents: return "Deletes the contents; keeps the parent folder."
        case .generatedFiles: return "Deletes only verified generated files from this scan. Source, test evidence, installed tool bundles, and the parent folder stay."
        case .simulatorDevices: return "Refused: DiskSage deletes simulators one device at a time."
        case .simulatorDevice: return "Deletes this one simulator device with simctl, including its installed apps and their data."
        case .simulatorRuntime: return "Deletes this one unused or unusable simulator runtime image with simctl. Xcode can download it again if needed."
        case .toolCommand: return "Runs the tool's own cleanup command. The tool decides what to keep."
        case .projectCache: return "Deletes this Git-ignored project cache folder after re-checking that it holds no tracked files, nested Git repositories, or active processes."
        }
    }
}

struct CandidateRiskView: View {
    let candidate: CleanupCandidate
    @State private var showsDetails = false

    var body: some View {
        HStack(spacing: 5) {
            Text(candidate.risk.title)
            Button { showsDetails = true } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Risk and deletion details for \(candidate.name)")
                .help(candidate.reason)
                .popover(isPresented: $showsDetails) {
                    CandidateDetailsView(candidate: candidate)
                }
        }
    }
}

private struct CandidateDetailsView: View {
    let candidate: CleanupCandidate

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(candidate.name).font(.headline)
            LabeledContent("Risk", value: candidate.risk.title)
            Text(candidate.reason)
            Label { Text(candidate.deletionScope) } icon: { Image(systemName: "trash") }
                .font(.callout)
            Text(candidate.url.path).font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .lineLimit(nil)
        .multilineTextAlignment(.leading)
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
