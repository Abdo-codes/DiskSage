import Foundation

/// Keep each operation and count together so the entire sentence can be localized.
enum CleanupItemText {
    static func confirmation(_ count: Int, toTrash: Bool) -> LocalizedStringResource {
        if toTrash {
            return count == 1
                ? "Move \(count, format: .number) item to Trash?"
                : "Move \(count, format: .number) items to Trash?"
        }
        return count == 1
            ? "Permanently delete \(count, format: .number) item?"
            : "Permanently delete \(count, format: .number) items?"
    }

    static func hidden(_ count: Int) -> LocalizedStringResource {
        count == 1
            ? "\(count, format: .number) selected item is hidden by the filters."
            : "\(count, format: .number) selected items are hidden by the filters."
    }

    static func success(_ count: Int, estimatedSize: String, toTrash: Bool) -> LocalizedStringResource {
        if toTrash {
            return count == 1
                ? "Moved \(count, format: .number) item to Trash · \(estimatedSize) estimated"
                : "Moved \(count, format: .number) items to Trash · \(estimatedSize) estimated"
        }
        return count == 1
            ? "Deleted \(count, format: .number) item · \(estimatedSize) estimated"
            : "Deleted \(count, format: .number) items · \(estimatedSize) estimated"
    }
}
