import Foundation
import Testing
@testable import DiskSage

struct CleanupItemTextTests {
    @Test func permanentActionAndTrashUseDifferentVerbsAndMatchTheCount() {
        for (count, noun) in [(0, "items"), (1, "item"), (2, "items"), (1_234, "items")] {
            let quantity = "\(count.formatted()) \(noun)"
            let permanent = CleanupItemText.confirmation(count, toTrash: false)
            let trash = CleanupItemText.confirmation(count, toTrash: true)
            #expect(String(localized: permanent) == "Permanently delete \(quantity)?")
            #expect(String(localized: trash) == "Move \(quantity) to Trash?")
        }
    }

    @Test func hiddenSelectionWarningAgreesWithTheNumberOutsideTheCurrentFilter() {
        #expect(String(localized: CleanupItemText.hidden(1)) == "1 selected item is hidden by the filters.")
        #expect(String(localized: CleanupItemText.hidden(2)) == "2 selected items are hidden by the filters.")
    }

    @Test func successPreservesSizeAndRecoverySemantics() {
        for (count, noun) in [(0, "items"), (1, "item"), (2, "items")] {
            let size = Int64(count * 4096).diskSize
            let permanent = CleanupItemText.success(count, estimatedSize: size, toTrash: false)
            let trash = CleanupItemText.success(count, estimatedSize: size, toTrash: true)
            #expect(String(localized: permanent) == "Deleted \(count) \(noun) · \(size) estimated")
            #expect(String(localized: trash) == "Moved \(count) \(noun) to Trash · \(size) estimated")
        }
    }
}
