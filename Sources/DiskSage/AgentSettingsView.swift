import AppKit
import SwiftUI

struct AgentSettingsView: View {
    @AppStorage("agentProvider") private var provider: AgentProvider = AppDistribution.defaultAgentProvider
    @AppStorage("codexExecutablePath") private var codexPath = ""
    @AppStorage("codexModel") private var codexModel = ""
    @AppStorage("claudeExecutablePath") private var claudePath = ""
    @AppStorage("claudeModel") private var claudeModel = ""
    @AppStorage("agentMetadataConsent") private var codexConsent = false
    @AppStorage("claudeMetadataConsent") private var claudeConsent = false
    @State private var appleUnavailableReason = AppleAdvisor.unavailableReason
    @AppStorage("builtInAgentCleanupEnabled") private var builtInCleanup = false
    @AppStorage("agentCleanupPolicy") private var cleanupPolicy = AgentCleanupPolicy.confirm.rawValue

    var body: some View {
        Section("Cleanup Agent") {
            if AppDistribution.isMacAppStore {
                LabeledContent("Agent", value: AgentProvider.apple.title)
                appleSectionContent
            } else {
                Picker("Agent", selection: $provider) {
                    ForEach(AppDistribution.supportedProviders) { agent in Text(agent.title).tag(agent) }
                }
                switch provider {
                case .codex:
                    CLISettingsView(provider: .codex, executablePath: $codexPath, model: $codexModel, consent: $codexConsent)
                case .claude:
                    CLISettingsView(provider: .claude, executablePath: $claudePath, model: $claudeModel, consent: $claudeConsent)
                case .ollama:
                    OllamaSettingsView()
                case .apple:
                    appleSectionContent
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appleUnavailableReason = AppleAdvisor.unavailableReason
        }
        Section("Advisor tools") {
            Toggle("Allow built-in advisors to request cleanup", isOn: $builtInCleanup)
                .disabled(!AppDistribution.isMacAppStore && cleanupPolicy == AgentCleanupPolicy.disabled.rawValue)
            if AppDistribution.isMacAppStore {
                Text("Requests require your confirmation before moving items to Trash. No metadata leaves this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Requests follow the cleanup access policy in MCP settings. Advisors receive metadata only.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("MCP settings…") {
                    NotificationCenter.default.post(name: .diskSageOpenWindow, object: "mcp")
                }
            }
        }
    }

    @ViewBuilder
    private var appleSectionContent: some View {
        Label(appleUnavailableReason ?? "Available on this Mac", systemImage: appleUnavailableReason == nil ? "checkmark.circle" : "exclamationmark.triangle")
            .foregroundStyle(appleUnavailableReason == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        Text("Apple’s Foundation Models process cleanup metadata on this Mac. No CLI, account, or remote provider is used. If unavailable, DiskSage explains why; it never switches to a remote agent automatically.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
