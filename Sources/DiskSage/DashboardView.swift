import AppKit
import SwiftUI

struct MenuBarView: View {
    @Bindable var model: AppModel
    var heightLimit: CGFloat?
    var onNaturalHeightChange: ((CGFloat) -> Void)?
    let openReview: () -> Void
    let openSettings: () -> Void
    let openHistory: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DashboardHeader(status: model.dashboardPresentation.awaitingConfirmation ? String(localized: "Confirmation required") : model.statusMessage,
                            working: model.dashboardPresentation.isWorking, canScan: !model.isBusy,
                            rescan: model.scan, openSettings: openSettings)
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
                .background(HeightReporter(section: .header))
            if let heightLimit {
                ScrollView {
                    DashboardContent(model: model, openReview: openReview, openHistory: openHistory)
                        .background(HeightReporter(section: .content))
                }
                .scrollIndicators(.automatic)
                .frame(maxHeight: heightLimit)
            } else {
                DashboardContent(model: model, openReview: openReview, openHistory: openHistory)
                    .background(HeightReporter(section: .content))
            }
            DashboardFooter(canQuit: !model.isCleaning, openLogs: model.openCleanupLogs)
                .background(HeightReporter(section: .footer))
        }
        .onPreferenceChange(DashboardHeightKey.self) { heights in
            guard heightLimit != nil, heights.count == 3 else { return }
            let total = heights.values.reduce(0, +)
            if total > 0 { onNaturalHeightChange?(total) }
        }
        .frame(width: 368, height: heightLimit)
        .fixedSize(horizontal: false, vertical: heightLimit == nil)
        .foregroundStyle(.primary)
        .background(DashboardTheme.readingSurface)
    }
}

private enum DashboardHeightSection: Hashable { case header, content, footer }

private struct DashboardHeightKey: PreferenceKey {
    static let defaultValue: [DashboardHeightSection: CGFloat] = [:]
    static func reduce(value: inout [DashboardHeightSection: CGFloat], nextValue: () -> [DashboardHeightSection: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct HeightReporter: View {
    let section: DashboardHeightSection
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: DashboardHeightKey.self, value: [section: proxy.size.height])
        }
    }
}

private struct DashboardContent: View {
    let model: AppModel
    let openReview: () -> Void
    let openHistory: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DiskUsageCard(usage: model.diskUsage)
            if let progress = model.scanProgress { ScanProgressView(progress: progress) }
            Divider()
            CleanupOverviewCard(breakdown: CleanupBreakdown(candidates: model.candidates),
                                count: model.candidates.count, scanning: model.isScanning, hasScanned: model.lastScanDate != nil,
                                hasWarnings: !model.scanWarnings.isEmpty, affectedBySchedule: model.scanAffectedBySchedule)
            DashboardActions(model: model, openReview: openReview)
            if let error = model.errorMessage {
                DashboardWarning(message: "\(error)", maximumLines: 3)
            }
            Divider()
            DashboardActivityView(events: model.recentActivity, error: model.activityError, openHistory: openHistory)
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
    }
}

private struct DashboardActions: View {
    let model: AppModel
    let openReview: () -> Void
    @State private var authorizedFolderCount = SandboxBookmarkStore.shared.folders().count

    var body: some View {
        let presentation = model.dashboardPresentation
        VStack(alignment: .leading, spacing: 8) {
            ScanFreshnessView(model: model)
            if AppDistribution.isMacAppStore && authorizedFolderCount == 0 {
                Button {
                    NotificationCenter.default.post(name: .diskSageOpenWindow, object: "folders")
                } label: {
                    HStack {
                        Text("Authorize Folders…")
                        Spacer()
                        Image(systemName: "folder.badge.plus")
                    }
                    .frame(maxWidth: .infinity)
                }
                .modifier(DashboardActionStyle(prominent: true)).controlSize(.large)
                .help("Choose folders like ~/Developer or DerivedData so DiskSage can scan them.")
            } else {
                Button {
                    if presentation.primaryAction == .scan {
                        model.scan()
                    } else {
                        UserDefaults.standard.set(presentation.reviewSection, forKey: "reviewSelectedSection")
                        openReview()
                    }
                } label: {
                    HStack {
                        Text(presentation.primaryTitle)
                        Spacer()
                        Image(systemName: presentation.primaryAction == .scan ? "arrow.clockwise" : "arrow.right")
                    }
                    .frame(maxWidth: .infinity)
                }
                .modifier(DashboardActionStyle(prominent: true)).controlSize(.large)
            }
            Button {
                UserDefaults.standard.set("caches", forKey: "reviewSelectedSection")
                openReview()
                model.requestLowRiskCleanup()
            } label: {
                Label("Clean Low-Risk Items…", systemImage: "sparkles.rectangle.stack")
                    .frame(maxWidth: .infinity)
            }
            .modifier(DashboardActionStyle()).controlSize(.large)
            .disabled(!presentation.canCleanNow || (AppDistribution.isMacAppStore && authorizedFolderCount == 0))
            .help("Review and confirm low-risk cleanup now, regardless of the low-disk threshold.")
            if AppDistribution.supportsWorktrees {
                Button {
                    UserDefaults.standard.set("worktrees", forKey: "reviewSelectedSection")
                    openReview()
                    model.store.send(.worktrees(.reviewUnused))
                } label: {
                    Label("Clean Unchanged Worktrees…", systemImage: "arrow.triangle.branch")
                        .frame(maxWidth: .infinity)
                }
                .modifier(DashboardActionStyle()).controlSize(.large)
                .disabled(model.isBusy)
                .help("Review eligible checkouts, ignored files and retained branches. Nothing is removed until you confirm.")
            }
            if model.isScanning || model.isAdvising {
                Button("Cancel", action: model.cancelCurrentOperation)
                    .buttonStyle(.borderless).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                AgentReviewButton(model: model, compact: true)
            }
        }
        .onAppear {
            if AppDistribution.isMacAppStore {
                authorizedFolderCount = SandboxBookmarkStore.shared.folders().count
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .diskSageAuthorizedFoldersChanged)) { _ in
            if AppDistribution.isMacAppStore {
                authorizedFolderCount = SandboxBookmarkStore.shared.folders().count
            }
        }
    }
}

private struct DashboardHeader: View {
    let status: String
    let working: Bool
    let canScan: Bool
    let rescan: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            BrandIconBadge(size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("DiskSage").font(.headline)
                Text(status).font(.caption).foregroundStyle(DashboardTheme.muted).lineLimit(1).help(status)
            }
            Spacer(minLength: 4)
            if working {
                ProgressView().controlSize(.small).accessibilityLabel(status)
            } else {
                Button(action: rescan) { Image(systemName: "arrow.clockwise") }
                    .disabled(!canScan).help("Scan again").accessibilityLabel("Scan again")
            }
            Button(action: openSettings) { Image(systemName: "gearshape") }
                .help("Settings").accessibilityLabel("Settings")
        }
        .buttonStyle(.borderless).controlSize(.small)
    }
}

private struct DashboardFooter: View {
    let canQuit: Bool
    let openLogs: () -> Void
    @AppStorage("automaticCleanupEnabled") private var automaticCleanupEnabled = AppDistribution.defaultAutomaticCleanupEnabled
    @AppStorage("cleanupThresholdGiB") private var cleanupThresholdGiB = 15

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: automaticCleanupEnabled ? "checkmark.shield" : "pause.circle")
                .foregroundStyle(automaticCleanupEnabled ? DashboardTheme.brandSage : .secondary)
                .accessibilityHidden(true)
            if automaticCleanupEnabled {
                Text("Low-disk auto below \(cleanupThresholdGiB) GiB")
            } else {
                Text("Low-disk cleanup off")
            }
            Spacer()
            Button(action: openLogs) { Image(systemName: "doc.text.magnifyingglass") }
                .help("Open log folder").accessibilityLabel("Open log folder")
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .disabled(!canQuit).help(canQuit ? "Quit DiskSage" : "Wait for cleanup to finish before quitting")
        }
        .buttonStyle(.borderless).font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 11)
        .overlay(alignment: .top) { Divider() }
    }
}
