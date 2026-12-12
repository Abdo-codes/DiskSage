import SwiftUI

struct ScanProgress: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        case activity, discovery, authorizedFolders, inventories, generatedFiles, finalizing
        case builds(completed: Int, total: Int)

        var title: LocalizedStringResource {
            switch self {
            case .activity: "Checking active files"
            case .discovery: "Finding build folders and caches"
            case .authorizedFolders: "Checking authorized folders"
            case let .builds(completed, total): "Build folders checked · \(completed) of \(total)"
            case .inventories: "Checking remaining caches and tools"
            case .generatedFiles: "Checking generated files"
            case .finalizing: "Validating results"
            }
        }
    }

    let started: Date
    var stage: Stage

    typealias Update = @Sendable (Stage) async -> Void
    // Scoped to the calling scan. CLI requests and independent scans have no observer.
    @TaskLocal static var update: Update?
}

struct ScanProgressView: View {
    let progress: ScanProgress

    var body: some View {
        HStack(spacing: 8) {
            Text(progress.stage.title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(progress.started, style: .timer)
                .monospacedDigit().fixedSize()
                .accessibilityLabel("Elapsed time")
                .accessibilityValue(Text(progress.started, style: .timer))
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
