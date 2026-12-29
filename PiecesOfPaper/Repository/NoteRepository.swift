import UIKit
import os

enum NoteDirectory: String {
    case inbox, archived

    var url: URL? {
        switch self {
        case .inbox: FilePath.inboxUrl
        case .archived: FilePath.archivedUrl
        }
    }
}

struct NoteFileAttributes: Equatable {
    let fileURL: URL
    let creationDate: Date?
    let contentModificationDate: Date?
}

protocol NoteRepositoryProtocol: AnyObject {
    @MainActor var isCloudStorageActive: Bool { get }
    @MainActor func getFileAttributes(directory: NoteDirectory) async -> [NoteFileAttributes]
    func fileAttributes(at fileUrl: URL) -> NoteFileAttributes?
    @MainActor func setCloudUpdateHandler(_ handler: @escaping @MainActor () -> Void)
    @MainActor func open(fileUrl: URL) async throws -> NoteData
    @MainActor func save(_ entity: NoteEntity, to fileUrl: URL) async throws
    /// Keeps one document open for the file until endEditing; saves to the same
    /// URL go through it.
    @MainActor func beginEditing(fileUrl: URL) async
    @MainActor func endEditing(fileUrl: URL) async
    // Coordination happens off the main actor inside CoordinatedFileAccess, so
    // these only hop back here to keep callers and the index on one actor.
    @MainActor func delete(fileUrl: URL) async throws
    @MainActor func move(fileUrl: URL, to directory: NoteDirectory) async throws -> URL
    func duplicate(_ note: NoteData, in directory: NoteDirectory,
                   completion: @escaping (NoteData?) -> Void)
}

final class NoteRepository: NoteRepositoryProtocol {
    @MainActor private var cloudMonitor: CloudNoteMonitor?
    @MainActor private var cloudUpdateHandler: (@MainActor () -> Void)?
    @MainActor private var editingSlots: [URL: EditingSlot] = [:]

    private final class EditingSlot {
        var document: NoteDocument?
        var isOpening = false
    }

    @MainActor var isCloudStorageActive: Bool {
        FilePath.isiCloudActive
    }

    @MainActor
    func getFileAttributes(directory: NoteDirectory) async -> [NoteFileAttributes] {
        guard let directoryUrl = directory.url else { return [] }
        LegacyNoteMigrator.migrate(in: directoryUrl)
        guard FilePath.isiCloudActive else {
            stopCloudMonitor()
            return localFileAttributes(in: directoryUrl)
        }
        let directoryPath = directoryUrl.resolvingSymlinksInPath().path
        var seen = Set<URL>()
        return await monitor().items()
            .filter { $0.fileURL.resolvingSymlinksInPath().deletingLastPathComponent().path == directoryPath }
            .map {
                NoteFileAttributes(fileURL: resolveMigratedUrl($0.fileURL),
                                   creationDate: $0.creationDate,
                                   contentModificationDate: $0.contentModificationDate)
            }
            .filter { seen.insert($0.fileURL).inserted }
    }

    // The metadata query and already-open notes can still hold a pre-rename
    // .plist URL after LegacyNoteMigrator moved the file. Point such URLs at
    // the renamed file so enumeration and saves never target a path that no
    // longer exists (a save to the stale path would fork the note).
    private func resolveMigratedUrl(_ fileUrl: URL) -> URL {
        guard fileUrl.pathExtension == FilePath.legacyNoteFileExtension,
              !FileManager.default.fileExists(atPath: fileUrl.path) else { return fileUrl }
        let migratedUrl = fileUrl.deletingPathExtension()
            .appendingPathExtension(FilePath.noteFileExtension)
        return FileManager.default.fileExists(atPath: migratedUrl.path) ? migratedUrl : fileUrl
    }

    @MainActor
    func setCloudUpdateHandler(_ handler: @escaping @MainActor () -> Void) {
        cloudUpdateHandler = handler
    }

    // Fallback when notes are stored in the local Documents directory,
    // where NSMetadataQuery finds nothing.
    private func localFileUrls(in directoryUrl: URL) -> [URL] {
        guard var fileNames = try? FileManager.default.contentsOfDirectory(atPath: directoryUrl.path) else { return [] }
        fileNames = fileNames.filter {
            $0.hasSuffix("." + FilePath.noteFileExtension)
                || $0.hasSuffix("." + FilePath.legacyNoteFileExtension)
        }
        return fileNames.map { directoryUrl.appendingPathComponent($0) }
    }

    func fileAttributes(at fileUrl: URL) -> NoteFileAttributes? {
        guard let values = try? fileUrl.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) else {
            return nil
        }
        return NoteFileAttributes(fileURL: fileUrl,
                                  creationDate: values.creationDate,
                                  contentModificationDate: values.contentModificationDate)
    }

    func localFileAttributes(in directoryUrl: URL) -> [NoteFileAttributes] {
        localFileUrls(in: directoryUrl).map { fileUrl in
            let values = try? fileUrl.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            return NoteFileAttributes(fileURL: fileUrl,
                                      creationDate: values?.creationDate,
                                      contentModificationDate: values?.contentModificationDate)
        }
    }

    @MainActor
    private func monitor() -> CloudNoteMonitor {
        if let cloudMonitor { return cloudMonitor }
        let monitor = CloudNoteMonitor()
        monitor.onUpdate = { [weak self] in self?.cloudUpdateHandler?() }
        cloudMonitor = monitor
        return monitor
    }

    @MainActor
    private func stopCloudMonitor() {
        cloudMonitor?.stop()
        cloudMonitor = nil
    }

    @MainActor
    func open(fileUrl: URL) async throws -> NoteData {
        // No blanket fileExists guard: an undownloaded iCloud note has no local
        // file yet. Kick off the download and let UIDocument's coordinated read
        // wait for it. But a missing file that is not a ubiquitous item can
        // never arrive, and open() on it waits forever — fail fast instead
        // (stale index entry, note deleted from another device).
        if !FileManager.default.fileExists(atPath: fileUrl.path) {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: fileUrl)
            } catch {
                let isUbiquitous = (try? fileUrl.resourceValues(forKeys: [.isUbiquitousItemKey]))?
                    .isUbiquitousItem ?? false
                if !isUbiquitous {
                    Logger.noteRepository.error("Open target missing and not ubiquitous: \(fileUrl.path, privacy: .public)")
                    throw NoteRepositoryError.fileNotFound(path: fileUrl.path)
                }
            }
        }
        let document = NoteDocument(fileURL: fileUrl)
        let isSuccess = await document.open()
        // Close only after a successful open: close() on a failed document
        // never calls its completion handler and hangs the caller forever
        if isSuccess {
            await document.close()
            return NoteData(entity: document.entity, fileURL: fileUrl)
        } else {
            throw openFailureError(for: fileUrl)
        }
    }

    // UIDocument.open() reports only Bool, so the undownloaded case is
    // reconstructed from the item's downloading status; local files have no
    // ubiquitous resource values and keep the corrupt-file diagnosis.
    private func openFailureError(for fileUrl: URL) -> NoteRepositoryError {
        let values = try? fileUrl.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if let status = values?.ubiquitousItemDownloadingStatus, status != .current {
            return .fileNotDownloaded(path: fileUrl.path)
        }
        return .fileOpenFailed(path: fileUrl.path)
    }

    @MainActor
    func save(_ entity: NoteEntity, to fileUrl: URL) async throws {
        let targetUrl = resolveMigratedUrl(fileUrl)
        // .forCreating does not create intermediate directories; without this a
        // missing parent (fresh container, storage location change) fails the
        // save with no user-visible reason.
        try createDirectoryIfNeeded(at: targetUrl.deletingLastPathComponent())
        // While the slot is still opening its document, a transient one writes
        // instead of making the save wait for the open.
        guard let slot = editingSlots[fileUrl], !slot.isOpening else {
            let document = NoteDocument(fileURL: targetUrl, entity: entity)
            do {
                try await write(entity, with: document, to: targetUrl)
            } catch {
                await close(document)
                throw error
            }
            await close(document)
            return
        }
        let document = await editingDocument(in: slot, entity: entity, at: targetUrl)
        try await write(entity, with: document, to: targetUrl)
    }

    @MainActor
    func beginEditing(fileUrl: URL) async {
        let slot = EditingSlot()
        editingSlots[fileUrl] = slot
        let targetUrl = resolveMigratedUrl(fileUrl)
        // A blank note has no file until its first save, and open() waits
        // forever for a missing one; that save creates the document instead.
        guard FileManager.default.fileExists(atPath: targetUrl.path) else { return }
        slot.isOpening = true
        let document = NoteDocument(fileURL: targetUrl)
        if await document.open() {
            slot.document = document
        }
        slot.isOpening = false
    }

    @MainActor
    func endEditing(fileUrl: URL) async {
        guard let document = editingSlots.removeValue(forKey: fileUrl)?.document else { return }
        await close(document)
    }

    // The slot's document is replaced when it closed underneath the canvas or
    // follows a file that no longer sits at the note's URL.
    @MainActor
    private func editingDocument(in slot: EditingSlot, entity: NoteEntity, at targetUrl: URL) async -> NoteDocument {
        if let document = slot.document {
            let isAtTarget = document.fileURL.resolvingSymlinksInPath() == targetUrl.resolvingSymlinksInPath()
            if isAtTarget, !document.documentState.contains(.closed) { return document }
            await close(document)
        }
        let document = NoteDocument(fileURL: targetUrl, entity: entity)
        slot.document = document
        return document
    }

    // A saved document is an open one: it stays registered as a file presenter,
    // holding its drawing and slowing every later coordinated write, until it is
    // closed. close() on a document that never opened does not call back, yet a
    // failed creation leaves exactly that document registered.
    @MainActor
    private func close(_ document: NoteDocument) async {
        guard !document.documentState.contains(.closed) else {
            NSFileCoordinator.removeFilePresenter(document)
            return
        }
        await document.close()
    }

    @MainActor
    private func write(_ entity: NoteEntity, with document: NoteDocument, to targetUrl: URL) async throws {
        document.entity = entity
        let saveOperation: UIDocument.SaveOperation =
            FileManager.default.fileExists(atPath: targetUrl.path) ? .forOverwriting : .forCreating
        let success = await withCheckedContinuation { continuation in
            document.save(to: targetUrl, for: saveOperation) { continuation.resume(returning: $0) }
        }
        guard success else {
            Logger.noteRepository.error("""
            Save failed at \(targetUrl.path, privacy: .public): \
            \(String(describing: document.lastHandledError), privacy: .public)
            """)
            throw NoteRepositoryError.saveFailed(path: targetUrl.path, underlying: document.lastHandledError)
        }
        // UIDocument can report success while leaving nothing usable on disk
        // (issue #225 reports drawings vanishing right after save); trust the
        // file system over the completion flag.
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: targetUrl.path))?[.size] as? Int ?? 0
        guard fileSize > 0 else {
            Logger.noteRepository.error("Save reported success but no data exists at \(targetUrl.path, privacy: .public)")
            throw NoteRepositoryError.saveVerificationFailed(path: targetUrl.path)
        }
    }

    @MainActor
    func delete(fileUrl: URL) async throws {
        try await CoordinatedFileAccess.write(at: fileUrl, options: .forDeleting) { url in
            try FileManager.default.removeItem(at: url)
        }
    }

    @MainActor
    func move(fileUrl: URL, to directory: NoteDirectory) async throws -> URL {
        guard let directoryUrl = directory.url else {
            throw NoteRepositoryError.directoryNotAvailable
        }
        return try await move(fileUrl: fileUrl, toDirectoryAt: directoryUrl)
    }

    // NoteDirectory resolves to the app container, so tests reach the coordinated
    // move through this overload with a temporary directory instead.
    @MainActor
    func move(fileUrl: URL, toDirectoryAt directoryUrl: URL) async throws -> URL {
        try createDirectoryIfNeeded(at: directoryUrl)
        let toUrl = directoryUrl.appendingPathComponent(fileUrl.lastPathComponent)
        return try await CoordinatedFileAccess.move(from: fileUrl, to: toUrl)
    }

    private func createDirectoryIfNeeded(at directoryUrl: URL) throws {
        guard !FileManager.default.fileExists(atPath: directoryUrl.path) else { return }
        try FileManager.default.createDirectory(at: directoryUrl, withIntermediateDirectories: true)
    }

    func duplicate(_ note: NoteData, in directory: NoteDirectory,
                   completion: @escaping (NoteData?) -> Void) {
        guard let directoryUrl = directory.url else {
            completion(nil)
            return
        }
        duplicate(note, inDirectoryAt: directoryUrl, completion: completion)
    }

    func duplicate(_ note: NoteData, inDirectoryAt directoryUrl: URL,
                   completion: @escaping (NoteData?) -> Void) {
        do {
            try createDirectoryIfNeeded(at: directoryUrl)
        } catch {
            Logger.noteRepository.error("""
            Failed to create the duplicate destination \(directoryUrl.path, privacy: .public): \
            \(error.localizedDescription, privacy: .public)
            """)
            completion(nil)
            return
        }
        let newUrl = directoryUrl.appendingPathComponent(FilePath.fileName)
        let entity = NoteEntity(drawing: note.entity.drawing)
        let newDocument = NoteDocument(fileURL: newUrl, entity: entity)
        newDocument.save(to: newUrl, for: .forCreating) { success in
            guard success else {
                NSFileCoordinator.removeFilePresenter(newDocument)
                completion(nil)
                return
            }
            newDocument.close { _ in
                completion(NoteData(entity: entity, fileURL: newUrl))
            }
        }
    }
}

enum NoteRepositoryError: LocalizedError {
    case fileOpenFailed(path: String)
    case fileNotDownloaded(path: String)
    case fileNotFound(path: String)
    case saveFailed(path: String, underlying: Error?)
    case saveVerificationFailed(path: String)
    case directoryNotAvailable

    var errorDescription: String? {
        switch self {
        case .fileOpenFailed(let path):
            String(localized: "Failed to open the file at \(path).")
        case .fileNotDownloaded(let path):
            String(localized: "The note at \(path) has not finished downloading from iCloud.")
        case .fileNotFound(let path):
            String(localized: "No file exists at \(path).")
        case let .saveFailed(path, underlying):
            if let underlying {
                String(localized: "Failed to write \(path): \(underlying.localizedDescription)")
            } else {
                String(localized: "Failed to write \(path).")
            }
        case .saveVerificationFailed(let path):
            String(localized: "The save finished, but no data exists at \(path).")
        case .directoryNotAvailable:
            String(localized: "The directory is not available.")
        }
    }
}
