import Foundation

enum NoteStoreError: LocalizedError, Equatable {
    case openFailed(count: Int)
    case downloadFailed(count: Int)
    case saveFailed
    case deleteFailed
    case moveFailed
    case bulkMoveFailed(count: Int)

    var errorDescription: String? {
        switch self {
        case .openFailed(count: 1):
            String(localized: "Failed to load the note. The file may be corrupted.")
        case .openFailed(let count):
            String(localized: "Failed to load \(count) notes. The files may be corrupted.")
        case .downloadFailed(count: 1):
            String(localized: """
                Failed to download the note from iCloud. \
                Check your network connection and try again.
                """)
        case .downloadFailed(let count):
            String(localized: """
                Failed to download \(count) notes from iCloud. \
                Check your network connection and try again.
                """)
        case .saveFailed:
            String(localized: "Failed to save the note.")
        case .deleteFailed:
            String(localized: "Failed to delete the note.")
        case .moveFailed:
            String(localized: "Failed to move the note.")
        case .bulkMoveFailed(count: 1):
            String(localized: "Failed to move the note. It remains in place.")
        case .bulkMoveFailed(let count):
            String(localized: "Failed to move \(count) notes. They remain in place.")
        }
    }

    static func openFailure(from error: Error, count: Int) -> NoteStoreError {
        if case NoteRepositoryError.fileNotDownloaded = error {
            return .downloadFailed(count: count)
        }
        return .openFailed(count: count)
    }
}
