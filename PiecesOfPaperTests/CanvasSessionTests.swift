import Foundation
import Testing
import PencilKit
@testable import Pieces_of_Paper

@MainActor
struct CanvasSessionTests {
    @MainActor
    private final class Recorder {
        var drawings: [PKDrawing] = []
        var shouldFail = false
        var isSuspended = false

        func save(_ drawing: PKDrawing, _ note: NoteData) async throws -> NoteData {
            drawings.append(drawing)
            while isSuspended { await Task.yield() }
            if shouldFail { throw NoteRepositoryError.directoryNotAvailable }
            var saved = note
            saved.entity.drawing = drawing
            return saved
        }
    }

    private let recorder = Recorder()

    private func makeSession(debounce: Duration = .seconds(60),
                             maximumDelay: Duration = .seconds(600)) -> CanvasSession {
        CanvasSession(note: .createTestData(), debounce: debounce, maximumDelay: maximumDelay) { [recorder] in
            try await recorder.save($0, $1)
        }
    }

    private func waitForSave() async throws {
        for _ in 0..<500 where recorder.drawings.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func debounce_savesOnlyTheLastOfABurst() async throws {
        let session = makeSession(debounce: .milliseconds(200))
        let last = PKDrawing.stub(points: 4)
        session.drawingDidChange(.stub(points: 2))
        session.drawingDidChange(.stub(points: 3))
        session.drawingDidChange(last)
        #expect(recorder.drawings.isEmpty)

        try await waitForSave()
        await session.flush()

        #expect(recorder.drawings == [last])
    }

    @Test func maximumDelay_savesDespiteALongDebounce() async throws {
        let session = makeSession(maximumDelay: .milliseconds(50))
        session.drawingDidChange(.stub())
        try await waitForSave()
        #expect(recorder.drawings.count == 1)
    }

    @Test func seedingTheCanvas_schedulesNothing() {
        let session = makeSession()
        session.drawingDidChange(session.note.entity.drawing)
        #expect(!session.hasPendingSave)
    }

    @Test func flush_includesChangesMadeDuringAWrite() async {
        let session = makeSession()
        let first = PKDrawing.stub(points: 2)
        let second = PKDrawing.stub(points: 3)
        recorder.isSuspended = true
        session.drawingDidChange(first)
        let flush = Task { await session.flush() }
        while recorder.drawings.isEmpty { await Task.yield() }
        session.drawingDidChange(second)
        recorder.isSuspended = false

        #expect(await flush.value)
        #expect(recorder.drawings == [first, second])
        #expect(session.note.entity.drawing == second)
        #expect(!session.hasPendingSave)
    }

    @Test func failedSave_staysPendingAndIsRetried() async {
        let session = makeSession()
        let drawing = PKDrawing.stub()
        recorder.shouldFail = true
        #expect(await session.save(drawing) == false)
        #expect(session.isShowingSaveFailure)
        #expect(session.lastSaveFailed)
        #expect(session.hasPendingSave)

        recorder.shouldFail = false
        #expect(await session.flush())
        #expect(session.note.entity.drawing == drawing)
        #expect(!session.lastSaveFailed)
    }

    @Test func discard_dropsThePendingDrawing() async {
        let session = makeSession()
        session.drawingDidChange(.stub())
        session.discardPendingChanges()
        await session.flush()
        #expect(recorder.drawings.isEmpty)
    }
}
