import UIKit
import PencilKit

// MARK: - Canvas session

extension NoteStore {
    /// The note on the canvas. Assigning starts a new session, nil ends it.
    var openedNote: NoteData? {
        get { canvasSession?.note }
        set { canvasSession = newValue.map(makeCanvasSession) }
    }

    private func makeCanvasSession(for note: NoteData) -> CanvasSession {
        CanvasSession(note: note) { [weak self] drawing, note in
            guard let self else { throw CancellationError() }
            return try await save(drawing: drawing, to: note)
        }
    }

    /// Runs the document lifecycle of consecutive sessions strictly in order, so
    /// closing one can never close the document the next one just opened.
    func transitionCanvas(from old: CanvasSession?, to new: CanvasSession?) {
        let previous = canvasTransition
        canvasTransition = runInBackgroundTask(named: "Close note") { [noteRepository] in
            await old?.flush()
            await previous?.value
            if let old { await noteRepository.endEditing(fileUrl: old.note.fileURL) }
            if let new { await noteRepository.beginEditing(fileUrl: new.note.fileURL) }
        }
    }

    /// For scenePhase .inactive/.background, where the autosave debounce may
    /// never fire: iOS can suspend and then terminate the process first.
    @discardableResult
    func flushOpenCanvas() -> Task<Void, Never>? {
        guard let canvasSession, canvasSession.hasPendingSave else { return nil }
        return runInBackgroundTask(named: "Save open note") {
            await canvasSession.flush()
        }
    }

    private func runInBackgroundTask(named name: String,
                                     _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let application = UIApplication.shared
        var identifier = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard identifier != .invalid else { return }
            application.endBackgroundTask(identifier)
            identifier = .invalid
        }
        identifier = application.beginBackgroundTask(withName: name, expirationHandler: end)
        return Task {
            await work()
            end()
        }
    }
}
