import Foundation
import Testing
import PencilKit
@testable import Pieces_of_Paper

// Every document left open stays registered as a file presenter (issue #336)
@MainActor
struct NoteDocumentLifecycleTests {
    private let directory: URL
    private let fileUrl: URL
    private let repository = NoteRepository()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoteDocumentLifecycleTests-\(UUID().uuidString)")
        fileUrl = directory.appendingPathComponent("note.pop")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // Suites run in parallel in one process, so only this test's files count
    private var presenterCount: Int {
        let path = directory.resolvingSymlinksInPath().path
        return NSFileCoordinator.filePresenters.filter {
            $0.presentedItemURL?.resolvingSymlinksInPath().path.hasPrefix(path) ?? false
        }.count
    }

    private func writeNote(_ drawing: PKDrawing = PKDrawing()) throws -> NoteData {
        let entity = NoteEntity(drawing: drawing)
        try PropertyListEncoder().encode(entity).write(to: fileUrl)
        return NoteData(entity: entity, fileURL: fileUrl)
    }

    private func savedDrawing() throws -> PKDrawing {
        try PropertyListDecoder().decode(NoteEntity.self, from: Data(contentsOf: fileUrl)).drawing
    }

    private func makeStore() -> NoteStore {
        NoteStore(noteRepository: repository,
                  preferenceRepository: PreferenceRepositoryMock(),
                  metadataCacheRepository: NoteMetadataCacheRepositoryMock())
    }

    @Test func save_leavesNoPresenterOutsideEditing() async throws {
        for points in 1...5 {
            try await repository.save(NoteEntity(drawing: .stub(points: points)), to: fileUrl)
            #expect(presenterCount == 0)
        }
    }

    @Test func save_leavesNoPresenterAfterFailure() async throws {
        let blocker = directory.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        await #expect(throws: NoteRepositoryError.self) {
            try await repository.save(NoteEntity(drawing: PKDrawing()), to: blocker.appendingPathComponent("note.pop"))
        }
        #expect(presenterCount == 0)
    }

    @Test func open_leavesNoPresenterAfterFailure() async throws {
        try Data("not a property list".utf8).write(to: fileUrl)
        await #expect(throws: NoteRepositoryError.self) {
            _ = try await repository.open(fileUrl: fileUrl)
        }
        #expect(presenterCount == 0)
    }

    @Test func duplicate_leavesNoPresenter() async throws {
        let note = try writeNote(.stub())
        let duplicated: NoteData? = await withCheckedContinuation { continuation in
            repository.duplicate(note, inDirectoryAt: directory) { continuation.resume(returning: $0) }
        }
        #expect(duplicated != nil)
        #expect(presenterCount == 0)
    }

    @Test(arguments: [true, false])
    func editing_reusesOneDocument(fileExists: Bool) async throws {
        if fileExists { _ = try writeNote() }
        await repository.beginEditing(fileUrl: fileUrl)
        for points in 1...20 {
            let drawing = PKDrawing.stub(points: points)
            try await repository.save(NoteEntity(drawing: drawing), to: fileUrl)
            #expect(presenterCount == 1)
            #expect(try savedDrawing() == drawing)
        }
        await repository.endEditing(fileUrl: fileUrl)
        #expect(presenterCount == 0)
    }

    @Test func editing_recreatesFileDeletedUnderneath() async throws {
        _ = try writeNote()
        await repository.beginEditing(fileUrl: fileUrl)
        try await repository.delete(fileUrl: fileUrl)

        let drawing = PKDrawing.stub()
        try await repository.save(NoteEntity(drawing: drawing), to: fileUrl)

        #expect(try savedDrawing() == drawing)
        await repository.endEditing(fileUrl: fileUrl)
        #expect(presenterCount == 0)
    }

    // LegacyNoteMigrator renames without coordination, so the document is not told
    @Test func editing_followsLegacyRename() async throws {
        let legacyUrl = directory.appendingPathComponent("note.plist")
        try PropertyListEncoder().encode(NoteEntity(drawing: PKDrawing())).write(to: legacyUrl)
        await repository.beginEditing(fileUrl: legacyUrl)
        LegacyNoteMigrator.migrate(in: directory)

        let drawing = PKDrawing.stub()
        try await repository.save(NoteEntity(drawing: drawing), to: legacyUrl)

        #expect(!FileManager.default.fileExists(atPath: legacyUrl.path))
        #expect(try savedDrawing() == drawing)
        await repository.endEditing(fileUrl: legacyUrl)
        #expect(presenterCount == 0)
    }

    @Test func flushOpenCanvas_writesLatestDrawingBeforeDebounce() async throws {
        let store = makeStore()
        store.openedNote = try writeNote()
        await store.canvasTransition?.value
        let latest = PKDrawing.stub(points: 9)
        store.canvasSession?.drawingDidChange(.stub(points: 3))
        store.canvasSession?.drawingDidChange(latest)
        #expect(try savedDrawing() != latest)

        await store.flushOpenCanvas()?.value

        #expect(try savedDrawing() == latest)
        #expect(presenterCount == 1)
        #expect(store.flushOpenCanvas() == nil)
        store.openedNote = nil
        await store.canvasTransition?.value
        #expect(presenterCount == 0)
    }

    @Test func closingCanvas_writesPendingDrawingAndClosesDocument() async throws {
        let store = makeStore()
        store.openedNote = try writeNote()
        let latest = PKDrawing.stub()
        store.canvasSession?.drawingDidChange(latest)

        store.openedNote = nil
        await store.canvasTransition?.value

        #expect(try savedDrawing() == latest)
        #expect(presenterCount == 0)
    }

    // A second document for the file deadlocks against the canvas's save, but only
    // under some timings, so this counts opens instead of waiting for a hang (issue #336)
    @Test func loadingTheNoteOnTheCanvas_opensNoSecondDocument() async throws {
        let note = NoteData(entity: NoteEntity(drawing: PKDrawing()), fileURL: NoteRepositoryMock.TestFile.file1.url)
        let mock = NoteRepositoryMock(notes: [note])
        let store = NoteStore(noteRepository: mock,
                              preferenceRepository: PreferenceRepositoryMock(),
                              metadataCacheRepository: NoteMetadataCacheRepositoryMock())
        let entry = NoteIndexEntry(fileURL: note.fileURL, creationDate: nil, contentModificationDate: nil)
        let drawing = PKDrawing.stub()
        store.openedNote = note
        #expect(await store.canvasSession?.save(drawing) == true)

        #expect(await store.loadNote(entry)?.entity.drawing == drawing)
        #expect(mock.openCallCount == 0)

        store.openedNote = nil
        #expect(await store.loadNote(entry) != nil)
        #expect(mock.openCallCount == 1)
    }

    @Test func loadingWhileTheCanvasCloses_waitsForTheLastSave() async throws {
        let store = makeStore()
        store.openedNote = try writeNote()
        let latest = PKDrawing.stub(points: 7)
        store.canvasSession?.drawingDidChange(latest)
        store.openedNote = nil
        #expect(store.isOnCanvas(fileUrl))

        let entry = NoteIndexEntry(fileURL: fileUrl, creationDate: nil, contentModificationDate: nil)
        #expect(await store.loadNote(entry)?.entity.drawing == latest)
        #expect(!store.isOnCanvas(fileUrl))
        #expect(presenterCount == 0)
    }
}
