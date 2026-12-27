import SwiftUI

struct ManagementApprovalView: View {
    let request: ManagementApproval
    let approve: () -> Void
    let reject: () -> Void

    private var approvalTitle: LocalizedStringKey {
        if let schedule = request.schedule {
            return schedule.isEnabled ? "Authorize scheduled cleanup" : "Save paused schedule"
        }
        if request.previousSettings != nil { return "Apply settings" }
        if request.projectCacheRulesUpdate != nil { return "Update cache rules" }
        return "Allow metadata sharing"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(request.title, systemImage: "hand.raised")
                .font(.title2.weight(.semibold))
            Label("Requested by a connected agent", systemImage: "sparkles")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(request.details).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Decline", role: .cancel, action: reject).keyboardShortcut(.cancelAction)
                Button(approvalTitle, action: approve).buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 360)
    }
}
