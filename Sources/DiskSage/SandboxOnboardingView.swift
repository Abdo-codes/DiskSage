import SwiftUI

struct SandboxOnboardingView: View {
    enum Step: Int, CaseIterable, Identifiable {
        case welcome, folders
        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .welcome: "Welcome"
            case .folders: "Authorize Folders"
            }
        }
    }

    let model: AppModel
    let finish: () -> Void
    let openGeneralSettings: () -> Void
    @State private var step: Step
    @State private var authorizedCount = SandboxBookmarkStore.shared.folders().count

    init(
        model: AppModel,
        initialStep: Step = .welcome,
        finish: @escaping () -> Void,
        openGeneralSettings: @escaping () -> Void
    ) {
        self.model = model
        self.finish = finish
        self.openGeneralSettings = openGeneralSettings
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            SandboxOnboardingHeader(step: step)
            Divider()
            switch step {
            case .welcome:
                SandboxOnboardingWelcome(openGeneralSettings: openGeneralSettings)
            case .folders:
                Form {
                    AuthorizedFoldersSections()
                }
                .formStyle(.grouped)
                .padding(16)
            }
            Divider()
            HStack {
                Button("Skip for now", action: finish)
                Spacer()
                if step != .welcome {
                    Button("Back") { step = .welcome }
                }
                Button(step == .folders ? (authorizedCount > 0 ? "Done & Scan" : "Done") : "Continue") {
                    if step == .welcome {
                        step = .folders
                    } else {
                        finish()
                        if authorizedCount > 0 {
                            model.scan()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(18)
        }
        .frame(minWidth: 600, minHeight: 500)
        .onReceive(NotificationCenter.default.publisher(for: .diskSageAuthorizedFoldersChanged)) { _ in
            authorizedCount = SandboxBookmarkStore.shared.folders().count
        }
    }
}

private struct SandboxOnboardingHeader: View {
    let step: SandboxOnboardingView.Step

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BrandIconBadge(size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to DiskSage").font(.title2.weight(.semibold))
                    Text("Safe developer disk cleanup for macOS")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 20) {
                ForEach(SandboxOnboardingView.Step.allCases) { item in
                    let completed = item.rawValue < step.rawValue
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: completed ? "checkmark.circle.fill" : "\(item.rawValue + 1).circle")
                            .foregroundStyle(
                                completed
                                    ? AnyShapeStyle(DashboardTheme.brandSage)
                                    : (item == step ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            )
                    }
                    .foregroundStyle(item == step ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                }
                Spacer()
            }
            .font(.callout)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SandboxOnboardingWelcome: View {
    let openGeneralSettings: () -> Void

    var body: some View {
        Form {
            Section("Clean safely in App Sandbox") {
                Label("100% offline — no network connections or external tools", systemImage: "lock.shield")
                Label("Only inspects folders you explicitly authorize", systemImage: "folder.badge.gearshape")
                Label("Moves cleaned build artifacts and caches to the Trash", systemImage: "trash")
                Text("Low-disk automatic cleanup starts off by default. You can enable it or configure folder schedules anytime in General & Safety.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Review cleanup settings…", action: openGeneralSettings)
            }
            Section("On-device advice") {
                Text("When supported on this Mac, Apple’s on-device Foundation Models can help review cleanup candidates without leaving your device.")
                Text("You can manage authorized folders later in Settings → Folders.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(16)
    }
}
