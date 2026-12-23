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
        if let new { canvasDocumentUrls.append(new.note.fileURL) }
        canvasTransition = runInBackgroundTask(named: "Close note") { [weak self, noteRepository] in
            await old?.flush()
            await previous?.value
            if let old {
                await noteRepository.endEditing(fileUrl: old.note.fileURL)
                self?.releaseCanvasDocument(at: old.note.fileURL)
            }
            if let new { await noteRepository.beginEditing(fileUrl: new.note.fileURL) }
        }
    }

    private func releaseCanvasDocument(at fileUrl: URL) {
        guard let index = canvasDocumentUrls.firstIndex(of: fileUrl) else { return }
        canvasDocumentUrls.remove(at: index)
    }

    /// Whether a canvas still owns the file's document. Opening a second one next
    /// to it can deadlock: its coordinated read and the canvas's coordinated write
    /// wait for each other, and every later save queues up behind them (issue #336).
    func isOnCanvas(_ fileUrl: URL) -> Bool {
        // Symlinks are resolved because a URL handed over by the Files app can
        // spell the path of a listed note differently
        canvasDocumentUrls.contains {
            $0.lastPathComponent == fileUrl.lastPathComponent
                && $0.resolvingSymlinksInPath() == fileUrl.resolvingSymlinksInPath()
        }
    }

    /// The note as last saved from the canvas showing it, so callers need no second
    /// document. While a canvas is closing, waits for its document to be gone; nil
    /// means the file is free to open.
    func noteOnCanvas(at fileUrl: URL) async -> NoteData? {
        while isOnCanvas(fileUrl) {
            if var note = openedNote, note.fileURL.resolvingSymlinksInPath() == fileUrl.resolvingSymlinksInPath() {
                note.entity.tagIds = currentTagIds(for: note)
                return note
            }
            await canvasTransition?.value
        }
        return nil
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
