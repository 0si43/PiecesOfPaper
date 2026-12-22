import Foundation
import PencilKit

/// Owns the drawing of one open canvas from presentation to dismissal: debounces
/// autosaves and serializes the writes, so an older drawing can never land last.
@Observable
@MainActor
final class CanvasSession: Identifiable {
    typealias SaveAction = @MainActor (PKDrawing, NoteData) async throws -> NoteData

    /// Identifies the presentation, not the note: reopening a note is a new session
    nonisolated let id = UUID()
    /// The note as last written to disk
    private(set) var note: NoteData
    var isShowingSaveFailure = false
    private(set) var saveFailedMessage = ""
    @ObservationIgnored private(set) var lastSaveFailed = false
    /// The newest drawing handed to the session, saved or not
    @ObservationIgnored private(set) var latestDrawing: PKDrawing

    @ObservationIgnored private var needsSave = false
    @ObservationIgnored private var firstUnsavedChange: ContinuousClock.Instant?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var runningSave: Task<Bool, Never>?
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let maximumDelay: Duration
    @ObservationIgnored private let saveAction: SaveAction

    /// - Parameter maximumDelay: Caps the debounce. Handwriting rarely pauses for
    ///   the whole debounce, so without a cap a long passage would never be saved.
    init(note: NoteData,
         debounce: Duration = .seconds(1.5),
         maximumDelay: Duration = .seconds(10),
         saveAction: @escaping SaveAction) {
        self.note = note
        self.latestDrawing = note.entity.drawing
        self.debounce = debounce
        self.maximumDelay = maximumDelay
        self.saveAction = saveAction
    }

    var hasPendingSave: Bool {
        needsSave || runningSave != nil
    }

    func hasUnsavedChanges(comparedTo drawing: PKDrawing) -> Bool {
        drawing != note.entity.drawing
    }

    func drawingDidChange(_ drawing: PKDrawing) {
        // Seeding the canvas with the stored drawing also reports a change
        guard hasPendingSave || hasUnsavedChanges(comparedTo: drawing) else { return }
        latestDrawing = drawing
        needsSave = true
        scheduleSave()
    }

    @discardableResult
    func save(_ drawing: PKDrawing) async -> Bool {
        latestDrawing = drawing
        needsSave = true
        return await flush()
    }

    /// Writes everything handed over so far, including changes that arrive while
    /// a write is in flight. Returns false when the latest drawing is not on disk.
    @discardableResult
    func flush() async -> Bool {
        debounceTask?.cancel()
        debounceTask = nil
        if let runningSave { return await runningSave.value }
        guard needsSave else { return true }
        let task = Task { await writeUntilClean() }
        runningSave = task
        return await task.value
    }

    func discardPendingChanges() {
        debounceTask?.cancel()
        debounceTask = nil
        needsSave = false
        firstUnsavedChange = nil
    }

    private func scheduleSave() {
        let now = ContinuousClock.now
        let start = firstUnsavedChange ?? now
        firstUnsavedChange = start
        let deadline = min(now + debounce, start + maximumDelay)
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            await flush()
        }
    }

    private func writeUntilClean() async -> Bool {
        defer { runningSave = nil }
        while needsSave {
            needsSave = false
            firstUnsavedChange = nil
            do {
                note = try await saveAction(latestDrawing, note)
                lastSaveFailed = false
            } catch {
                // Kept pending, so the next stroke or scene change retries it
                needsSave = true
                lastSaveFailed = true
                saveFailedMessage = error.localizedDescription
                isShowingSaveFailure = true
                return false
            }
        }
        return true
    }
}
