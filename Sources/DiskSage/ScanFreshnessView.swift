import SwiftUI

struct ScanFreshnessView: View {
    let model: AppModel

    var body: some View {
        if let date = model.lastScanDate {
            VStack(alignment: .leading, spacing: 5) {
                Text("Last scan \(date, style: .relative) ago")
                    .font(.callout)
                    .foregroundStyle(DashboardTheme.muted)
                    .help(date.formatted())
                if model.scanAffectedBySchedule && !model.isScanning {
                    Label("Scheduled cleanup affected these estimates. Scan again to refresh them.",
                          systemImage: "arrow.clockwise")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
