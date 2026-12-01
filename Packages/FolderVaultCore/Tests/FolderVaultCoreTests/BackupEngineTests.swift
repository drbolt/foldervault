import Foundation
import Synchronization
import Testing
@testable import FolderVaultCore

@Suite("Backup engine")
struct BackupEngineTests {
    let drive = FakeDrive()
    let store = MemoryIndexStore()
    let jobID = UUID()

    func engine(limits: DeletionSafetyLimits = .init()) -> BackupEngine {
        BackupEngine(drive: drive, indexStore: store, limits: limits, concurrency: 3)
    }

    func job(_ folder: TempFolder, rootFolderID: String? = nil, exclusions: [String] = []) -> BackupJobSnapshot {
        BackupJobSnapshot(id: jobID, name: "Docs", sourceURL: folder.url, parentFolderID: "root", rootFolderID: rootFolderID, exclusions: exclusions)
    }

    func run(_ folder: TempFolder, approve: Bool = true, engine: BackupEngine? = nil, rootFolderID: String? = nil) async throws -> BackupResult {
        try await (engine ?? self.engine()).run(job(folder, rootFolderID: rootFolderID), approveDeletions: { _, _ in approve }, progress: { _ in })
    }

    @Test func firstRunUploadsEverything() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "A")
        try folder.write("sub/b.txt", "B")
        try folder.write("sub/deeper/c.txt", "C")
        try folder.mkdir("empty")
        try folder.write(".DS_Store", "junk")

        let result = try await run(folder)

        #expect(result.uploaded == 3)
        #expect(result.foldersCreated == 3)
        #expect(result.errors.isEmpty)
        let tree = await drive.tree(under: result.rootFolderID)
        #expect(Set(tree.keys) == ["a.txt", "sub", "sub/b.txt", "sub/deeper", "sub/deeper/c.txt", "empty"])
        let root = try await drive.file(id: result.rootFolderID)
        #expect(root.name == "Docs")
        #expect(root.appProperties?[BackupEngine.jobPropertyKey] == jobID.uuidString)
    }

    @Test func secondRunWithNoChangesDoesNothing() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "A")
        try folder.write("sub/b.txt", "B")
        _ = try await run(folder)

        let second = try await run(folder)

        #expect(second.uploaded == 0)
        #expect(second.updated == 0)
        #expect(second.trashed == 0)
        #expect(second.unchanged == 2)
        #expect(await drive.uploads == 2)
    }

    @Test func changedFileUploadsNewVersionOfSameDriveFile() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "first")
        let first = try await run(folder)
        let originalID = try #require(await drive.tree(under: first.rootFolderID)["a.txt"]?.id)

        try folder.write("a.txt", "second version", modified: Date.now.addingTimeInterval(60))
        let second = try await run(folder)

        #expect(second.updated == 1)
        #expect(second.uploaded == 0)
        let file = try #require(await drive.tree(under: first.rootFolderID)["a.txt"])
        #expect(file.id == originalID)
        #expect(await drive.content(of: originalID) == "second version")
    }

    @Test func touchedButIdenticalFileIsNotReuploaded() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "same")
        _ = try await run(folder)

        try folder.write("a.txt", "same", modified: Date.now.addingTimeInterval(3600))
        let second = try await run(folder)

        #expect(second.updated == 0)
        #expect(second.unchanged == 1)
    }

    @Test func deletedFileGoesToDriveTrash() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("keep.txt", "K")
        try folder.write("gone.txt", "G")
        let first = try await run(folder)

        try folder.remove("gone.txt")
        let second = try await run(folder)

        #expect(second.trashed == 1)
        let tree = await drive.tree(under: first.rootFolderID)
        #expect(tree["gone.txt"] == nil)
        #expect(tree["keep.txt"] != nil)
    }

    @Test func deletedFolderIsTrashedOnceWithItsContents() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("keep.txt", "K")
        try folder.write("old/one.txt", "1")
        try folder.write("old/nested/two.txt", "2")
        let first = try await run(folder)

        try folder.remove("old")
        let second = try await run(folder)

        #expect(second.trashed == 2)
        #expect(await drive.trashCalls == 1)
        let tree = await drive.tree(under: first.rootFolderID)
        #expect(Set(tree.keys) == ["keep.txt"])
    }

    @Test func renamedFileIsUploadedUnderNewNameAndOldOneTrashed() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("before.txt", "R")
        let first = try await run(folder)

        try FileManager.default.moveItem(at: folder.url.appending(path: "before.txt"), to: folder.url.appending(path: "after.txt"))
        let second = try await run(folder)

        #expect(second.uploaded == 1)
        #expect(second.trashed == 1)
        #expect(Set(await drive.tree(under: first.rootFolderID).keys) == ["after.txt"])
    }

    @Test func missingSourceFolderChangesNothing() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let first = try await run(folder)
        folder.cleanUp()

        await #expect(throws: BackupError.sourceMissing(folder.url.resolvingSymlinksInPath().path)) {
            try await run(folder)
        }
        #expect(await drive.trashCalls == 0)
        #expect(await drive.tree(under: first.rootFolderID)["a.txt"] != nil)
    }

    @Test func largeDeletionAsksAndCanBeSkipped() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        for i in 0..<20 { try folder.write("file\(i).txt", "\(i)") }
        let first = try await run(folder)
        for i in 0..<15 { try folder.remove("file\(i).txt") }

        let asked = Mutex<(Int, Int)?>(nil)
        let result = try await engine().run(job(folder), approveDeletions: { removing, total in
            asked.withLock { $0 = (removing, total) }
            return false
        }, progress: { _ in })

        #expect(asked.withLock { $0?.0 } == 15)
        #expect(asked.withLock { $0?.1 } == 20)
        #expect(result.deletionsSkipped)
        #expect(result.trashed == 0)
        #expect(await drive.tree(under: first.rootFolderID).count == 20)

        // Approving on the next run trashes them.
        let approved = try await run(folder, approve: true)
        #expect(approved.trashed == 15)
    }

    @Test func smallDeletionDoesNotAsk() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        for i in 0..<20 { try folder.write("file\(i).txt", "\(i)") }
        _ = try await run(folder)
        try folder.remove("file0.txt")

        let asked = Mutex(false)
        let result = try await engine().run(job(folder), approveDeletions: { _, _ in
            asked.withLock { $0 = true }
            return false
        }, progress: { _ in })

        #expect(asked.withLock { $0 } == false)
        #expect(result.trashed == 1)
    }

    @Test func lostIndexIsRebuiltFromDriveWithoutDuplicates() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try folder.write("a.txt", "A", modified: modified)
        try folder.write("sub/b.txt", "B", modified: modified)
        let first = try await run(folder)
        await store.delete(jobID: jobID)

        let second = try await run(folder, rootFolderID: first.rootFolderID)

        #expect(second.rootFolderID == first.rootFolderID)
        #expect(second.uploaded == 0)
        #expect(second.updated == 0)
        #expect(await drive.uploads == 2)
    }

    @Test func trashedBackupFolderIsReplaced() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "A")
        let first = try await run(folder)
        await drive.trashOutsideApp(first.rootFolderID)

        let second = try await run(folder)

        #expect(second.rootFolderID != first.rootFolderID)
        #expect(second.uploaded == 1)
        #expect(!second.warnings.isEmpty)
    }

    @Test func driveCopyDeletedElsewhereIsUploadedAgain() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("a.txt", "A")
        let first = try await run(folder)
        let fileID = try #require(await drive.tree(under: first.rootFolderID)["a.txt"]?.id)
        await drive.trashOutsideApp(fileID)

        try folder.write("a.txt", "A2", modified: Date.now.addingTimeInterval(120))
        let second = try await run(folder)

        #expect(second.updated == 1)
        #expect(second.errors.isEmpty)
        #expect(await drive.tree(under: first.rootFolderID)["a.txt"] != nil)
    }

    @Test func exclusionsAreRespected() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("keep.txt", "K")
        try folder.write("node_modules/pkg/index.js", "x")
        try folder.write("notes.tmp", "t")

        let result = try await engine().run(job(folder, exclusions: ["node_modules", "*.tmp"]), approveDeletions: { _, _ in true }, progress: { _ in })

        #expect(Set(await drive.tree(under: result.rootFolderID).keys) == ["keep.txt"])
    }

    @Test func folderInsideExternalTrashesIsRejected() async throws {
        let base = try TempFolder()
        defer { base.cleanUp() }
        let trashedFolder = base.url.appending(path: ".Trashes/501/MyDocs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trashedFolder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: trashedFolder.appending(path: "a.txt"))

        let snapshot = BackupJobSnapshot(id: jobID, name: "MyDocs", sourceURL: trashedFolder, parentFolderID: "root", rootFolderID: nil, exclusions: [])
        await #expect(throws: BackupError.sourceMissing(trashedFolder.standardizedFileURL.resolvingSymlinksInPath().path)) {
            try await engine().run(snapshot, approveDeletions: { _, _ in true }, progress: { _ in })
        }
    }

    @Test func emptyFolderChangesAppearInSummary() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.mkdir("empty-one")

        let first = try await run(folder)
        #expect(first.foldersCreated == 1)
        #expect(first.summary == "1 folder created")

        try folder.remove("empty-one")
        let second = try await run(folder)
        #expect(second.foldersTrashed == 1)
        #expect(second.summary == "1 folder moved to trash")
    }

    @Test func cancellingDuringApprovalThrowsCancelled() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        for i in 0..<15 { try folder.write("file\(i).txt", "\(i)") }
        _ = try await run(folder)
        for i in 0..<12 { try folder.remove("file\(i).txt") }

        let task = Task<BackupResult, any Error> {
            try await engine().run(job(folder), approveDeletions: { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }, progress: { _ in })
        }
        await #expect(throws: BackupError.cancelled) {
            try await task.value
        }
    }
}
