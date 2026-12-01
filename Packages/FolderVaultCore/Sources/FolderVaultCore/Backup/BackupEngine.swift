import Foundation
import Synchronization

/// Everything the engine needs to know about one backup, copied out of the app's database.
public struct BackupJobSnapshot: Sendable {
    public var id: UUID
    public var name: String
    public var sourceURL: URL
    /// The Drive folder the backup's own folder lives in.
    public var parentFolderID: String
    /// The backup's own folder in Drive, once it exists.
    public var rootFolderID: String?
    public var exclusions: [String]

    public init(id: UUID, name: String, sourceURL: URL, parentFolderID: String, rootFolderID: String?, exclusions: [String]) {
        self.id = id
        self.name = name
        self.sourceURL = sourceURL
        self.parentFolderID = parentFolderID
        self.rootFolderID = rootFolderID
        self.exclusions = exclusions
    }
}

public struct BackupProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case starting = "Starting"
        case reconciling = "Reading Google Drive"
        case scanning = "Scanning"
        case waitingForApproval = "Waiting for approval"
        case creatingFolders = "Creating folders"
        case uploading = "Uploading"
        case trashing = "Moving to trash"
        case finishing = "Finishing"
    }

    public var phase: Phase
    public var completedItems = 0
    public var totalItems = 0
    public var bytesUploaded: Int64 = 0
    public var totalBytes: Int64 = 0
    public var currentItem: String?

    public init(phase: Phase) {
        self.phase = phase
    }

    public var fractionCompleted: Double? {
        if totalBytes > 0 { return min(Double(bytesUploaded) / Double(totalBytes), 1) }
        if totalItems > 0 { return min(Double(completedItems) / Double(totalItems), 1) }
        return nil
    }
}

public struct BackupResult: Sendable, Equatable {
    public var rootFolderID: String = ""
    public var uploaded = 0
    public var updated = 0
    public var trashed = 0
    public var foldersCreated = 0
    public var foldersTrashed = 0
    public var unchanged = 0
    public var bytesUploaded: Int64 = 0
    public var errors: [String] = []
    public var warnings: [String] = []
    /// You declined the safety prompt, so nothing was trashed this time.
    public var deletionsSkipped = false

    public init() {}

    public var summary: String {
        var parts: [String] = []
        if uploaded > 0 { parts.append("\(uploaded) new") }
        if updated > 0 { parts.append("\(updated) updated") }
        if trashed > 0 { parts.append("\(trashed) moved to trash") }
        if parts.isEmpty {
            if foldersCreated > 0 {
                parts.append("\(foldersCreated) \(foldersCreated == 1 ? "folder" : "folders") created")
            }
            if foldersTrashed > 0 {
                parts.append("\(foldersTrashed) \(foldersTrashed == 1 ? "folder" : "folders") moved to trash")
            }
        }
        if parts.isEmpty { parts.append("No changes") }
        if !errors.isEmpty { parts.append("\(errors.count) failed") }
        if deletionsSkipped { parts.append("deletions skipped") }
        return parts.joined(separator: ", ")
    }
}

public enum BackupError: Error, LocalizedError, Sendable, Equatable {
    case sourceMissing(String)
    case sourceNotFolder(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .sourceMissing(let path):
            "The folder “\((path as NSString).lastPathComponent)” can't be found, so nothing was changed in Google Drive. Reconnect its drive or choose the folder again."
        case .sourceNotFolder(let path):
            "“\((path as NSString).lastPathComponent)” isn't a folder."
        case .cancelled:
            "The backup was stopped."
        }
    }
}

/// Answers "trash `removing` of `total` backed-up files?" Return false to skip deletions this run.
public typealias DeletionApprover = @Sendable (_ removing: Int, _ total: Int) async -> Bool

/// Mirrors a folder on the Mac into a folder in Google Drive.
///
/// New files are uploaded, changed files get a new version of the same Drive file (so Drive's
/// version history keeps older copies), and files deleted on the Mac go to Drive's trash.
public struct BackupEngine: Sendable {
    /// Tag stored on the backup's top folder so it can be recognized later.
    public static let jobPropertyKey = "folderVaultJob"

    private let drive: any DriveAPI
    private let indexStore: any IndexStoring
    private let limits: DeletionSafetyLimits
    private let concurrency: Int

    public init(drive: any DriveAPI, indexStore: any IndexStoring, limits: DeletionSafetyLimits = .init(), concurrency: Int = 4) {
        self.drive = drive
        self.indexStore = indexStore
        self.limits = limits
        self.concurrency = max(1, concurrency)
    }

    public func run(
        _ job: BackupJobSnapshot,
        approveDeletions: DeletionApprover,
        progress: @escaping @Sendable (BackupProgress) -> Void
    ) async throws -> BackupResult {
        let reporter = ProgressReporter(progress)
        reporter.update { $0 = BackupProgress(phase: .starting) }

        // 1. Make sure the source folder is really there. An unplugged drive must never
        //    look like "everything was deleted". Also guard against folders moved to Trash
        //    (both the user's .Trash and external-volume .Trashes).
        let source = job.sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory),
              !source.pathComponents.contains(".Trash"),
              !source.pathComponents.contains(".Trashes") else {
            throw BackupError.sourceMissing(source.path)
        }
        guard isDirectory.boolValue else { throw BackupError.sourceNotFolder(source.path) }

        var result = BackupResult()
        var index = try await indexStore.load(jobID: job.id) ?? BackupIndex()

        do {
            // 2. Find (or create) the backup's folder in Drive.
            let rootID = try await resolveRoot(for: job, index: &index, result: &result, reporter: reporter)
            result.rootFolderID = rootID
            try await indexStore.save(index, jobID: job.id)

            try await perform(job, source: source, index: &index, result: &result, approveDeletions: approveDeletions, reporter: reporter)
        } catch {
            // Keep whatever finished so the next run doesn't redo it.
            if index.rootFolderID != nil {
                try? await indexStore.save(index, jobID: job.id)
            }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw BackupError.cancelled }
            throw error
        }

        reporter.update { $0.phase = .finishing }
        try await indexStore.save(index, jobID: job.id)
        return result
    }

    private func perform(
        _ job: BackupJobSnapshot,
        source: URL,
        index: inout BackupIndex,
        result: inout BackupResult,
        approveDeletions: DeletionApprover,
        reporter: ProgressReporter
    ) async throws {
        // 3. Scan the Mac folder and work out what changed.
        reporter.update { $0.phase = .scanning }
        let snapshot = LocalScanner.scan(root: source, rules: .withSystemPatterns(job.exclusions))
        result.warnings += snapshot.warnings
        try Task.checkCancellation()

        var plan = BackupPlanner.plan(local: snapshot, index: index)
        result.unchanged = plan.unchangedCount

        // Same size but a new date (touched, or restored from elsewhere): only upload if the contents differ.
        for path in plan.filesToVerify {
            try Task.checkCancellation()
            guard let info = snapshot.files[path], let entry = index.files[path] else { continue }
            let localMD5 = try? FileHasher.md5(of: source.appending(path: path))
            if let localMD5, localMD5 == entry.md5 {
                index.files[path]?.modified = info.modified
                result.unchanged += 1
            } else {
                plan.filesToUpdate.append(path)
            }
        }

        // 4. Safety check before trashing a large share of the backup.
        if limits.requiresConfirmation(removing: plan.removedFileCount, of: index.files.count) {
            reporter.update { $0.phase = .waitingForApproval }
            let approved = await approveDeletions(plan.removedFileCount, index.files.count)
            try Task.checkCancellation()
            if !approved {
                plan.filesToTrash = []
                plan.foldersToTrash = []
                result.deletionsSkipped = true
            }
        }

        let uploads = plan.filesToUpload.map { (path: $0, existingID: String?.none) }
            + plan.filesToUpdate.map { (path: $0, existingID: index.files[$0]?.driveID) }
        let totalBytes = uploads.reduce(Int64(0)) { $0 + (snapshot.files[$1.path]?.size ?? 0) }
        reporter.update {
            $0.totalItems = plan.foldersToCreate.count + uploads.count + plan.filesToTrash.count + plan.foldersToTrash.count
            $0.totalBytes = totalBytes
        }

        // 5. Create new folders, parents first.
        reporter.update { $0.phase = .creatingFolders }
        for path in plan.foldersToCreate {
            try Task.checkCancellation()
            guard let parentID = index.folders[BackupPath.parent(of: path)] else { continue }
            do {
                let folder = try await drive.createFolder(name: BackupPath.name(of: path), parentID: parentID, appProperties: [:])
                index.folders[path] = folder.id
                result.foldersCreated += 1
            } catch let error as DriveError where !error.stopsBackup {
                result.errors.append("Couldn't create folder “\(path)”: \(error.localizedDescription)")
            }
            reporter.update { $0.completedItems += 1 }
        }

        // 6. Upload new and changed files, a few at a time.
        reporter.update { $0.phase = .uploading }
        try await upload(uploads, job: job, source: source, snapshot: snapshot, index: &index, result: &result, reporter: reporter)

        // 7. Trash what's gone from the Mac.
        reporter.update { $0.phase = .trashing }
        for path in plan.filesToTrash {
            try Task.checkCancellation()
            guard let entry = index.files[path] else { continue }
            do {
                try await drive.trash(fileID: entry.driveID)
                result.trashed += 1
                index.files[path] = nil
            } catch let error as DriveError where error.isNotFound {
                index.files[path] = nil
            } catch let error as DriveError where !error.stopsBackup {
                result.errors.append("Couldn't trash “\(path)”: \(error.localizedDescription)")
            }
            reporter.update { $0.completedItems += 1 }
        }
        for path in plan.foldersToTrash {
            try Task.checkCancellation()
            guard let folderID = index.folders[path] else { continue }
            let filesInside = index.files.keys.filter { BackupPath.isInside($0, folder: path) }.count
            do {
                try await drive.trash(fileID: folderID)
                result.trashed += filesInside
                result.foldersTrashed += 1
                index.removeFolder(path)
            } catch let error as DriveError where error.isNotFound {
                index.removeFolder(path)
            } catch let error as DriveError where !error.stopsBackup {
                result.errors.append("Couldn't trash folder “\(path)”: \(error.localizedDescription)")
            }
            reporter.update { $0.completedItems += 1 }
        }
    }

    private enum UploadOutcome: Sendable {
        case uploaded(path: String, file: DriveFile, info: LocalFileInfo, md5: String, isUpdate: Bool)
        case mismatched(path: String, file: DriveFile, info: LocalFileInfo)
        case failed(path: String, message: String)
    }

    private func upload(
        _ uploads: [(path: String, existingID: String?)],
        job: BackupJobSnapshot,
        source: URL,
        snapshot: LocalSnapshot,
        index: inout BackupIndex,
        result: inout BackupResult,
        reporter: ProgressReporter
    ) async throws {
        var pending = uploads.makeIterator()
        var saveCounter = 0
        let folders = index.folders
        let drive = drive

        try await withThrowingTaskGroup(of: UploadOutcome.self) { group in
            func startNext() -> Bool {
                while let next = pending.next() {
                let path = next.path
                let existingID = next.existingID
                guard let info = snapshot.files[path] else { continue }
                let parentID = folders[BackupPath.parent(of: path)]
                let fileURL = source.appending(path: path)
                group.addTask {
                    try Task.checkCancellation()
                    guard existingID != nil || parentID != nil else {
                        return .failed(path: path, message: "Its folder couldn't be created.")
                    }
                    reporter.update { $0.currentItem = BackupPath.name(of: path) }
                    let tracker = reporter.byteTracker()
                    defer { tracker.finish(total: info.size) }
                    do {
                        let localMD5 = try FileHasher.md5(of: fileURL)
                        var file: DriveFile
                        do {
                            file = try await drive.upload(
                                fileAt: fileURL, name: BackupPath.name(of: path), parentID: parentID,
                                replacing: existingID, modifiedTime: info.modified, appProperties: [:],
                                progress: { tracker.report($0) }
                            )
                        } catch let error as DriveError where error.isNotFound && existingID != nil && parentID != nil {
                            // Someone deleted the Drive copy. Upload it fresh.
                            tracker.report(0)
                            file = try await drive.upload(
                                fileAt: fileURL, name: BackupPath.name(of: path), parentID: parentID,
                                replacing: nil, modifiedTime: info.modified, appProperties: [:],
                                progress: { tracker.report($0) }
                            )
                        }
                        if let remote = file.md5Checksum, remote != localMD5 {
                            return .mismatched(path: path, file: file, info: info)
                        }
                        return .uploaded(path: path, file: file, info: info, md5: localMD5, isUpdate: existingID != nil)
                    } catch let error as DriveError where error.stopsBackup {
                        throw error
                    } catch let error as URLError where Self.stopsBackup(error) {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // One unreadable or rejected file shouldn't stop the rest.
                        return .failed(path: path, message: error.localizedDescription)
                    }
                }
                return true
                }
                return false
            }

            for _ in 0..<concurrency where startNext() {}

            while let outcome = try await group.next() {
                switch outcome {
                case .uploaded(let path, let file, let info, let md5, let isUpdate):
                    index.files[path] = .init(driveID: file.id, size: info.size, modified: info.modified, md5: md5)
                    if isUpdate { result.updated += 1 } else { result.uploaded += 1 }
                    result.bytesUploaded += info.size
                case .mismatched(let path, let file, let info):
                    // Keep the Drive ID but mark the size unknown so the next run uploads it again.
                    index.files[path] = .init(driveID: file.id, size: -1, modified: info.modified, md5: nil)
                    result.errors.append(DriveError.checksumMismatch(path).localizedDescription)
                case .failed(let path, let message):
                    result.errors.append("“\(path)”: \(message)")
                }
                reporter.update { $0.completedItems += 1 }

                saveCounter += 1
                if saveCounter % 50 == 0 { try? await indexStore.save(index, jobID: job.id) }
                _ = startNext()
            }
        }
    }

    /// No connection or a cancelled request: every other file would fail the same way.
    static func stopsBackup(_ error: URLError) -> Bool {
        [.cancelled, .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff].contains(error.code)
    }

    /// Returns the backup's top folder ID, creating the folder if it doesn't exist (or was trashed),
    /// and rebuilding the index from Drive if it was lost.
    private func resolveRoot(for job: BackupJobSnapshot, index: inout BackupIndex, result: inout BackupResult, reporter: ProgressReporter) async throws -> String {
        let candidate = index.rootFolderID ?? job.rootFolderID
        if let candidate {
            do {
                let folder = try await drive.file(id: candidate)
                if folder.isFolder, folder.trashed != true {
                    if index.rootFolderID != candidate || index.isEmpty {
                        reporter.update { $0.phase = .reconciling }
                        index = try await reconcile(rootID: candidate)
                    }
                    return candidate
                }
            } catch let error as DriveError where error.isNotFound {
                // Fall through and make a new one.
            }
            result.warnings.append("The backup folder in Google Drive was missing or in the trash, so a new one was created and everything was uploaded again.")
        }

        let folder = try await drive.createFolder(name: job.name, parentID: job.parentFolderID, appProperties: [Self.jobPropertyKey: job.id.uuidString])
        index = BackupIndex(rootFolderID: folder.id)
        return folder.id
    }

    /// Rebuilds the index by reading the backup folder's tree in Drive, so a lost index
    /// (new Mac, reinstall) doesn't upload everything twice.
    func reconcile(rootID: String) async throws -> BackupIndex {
        var index = BackupIndex(rootFolderID: rootID)
        var queue = [(path: "", id: rootID)]
        while let folder = queue.popLast() {
            try Task.checkCancellation()
            for child in try await drive.children(ofFolder: folder.id) where child.trashed != true {
                // Skip Drive items containing "/" since macOS POSIX paths cannot represent "/" in a filename segment.
                guard !child.name.contains("/") else { continue }
                let path = BackupPath.normalize(BackupPath.join(folder.path, child.name))
                if child.isFolder {
                    guard index.folders[path] == nil else { continue }
                    index.folders[path] = child.id
                    queue.append((path, child.id))
                } else if !child.isGoogleWorkspaceFile, !child.isShortcut, index.files[path] == nil {
                    index.files[path] = .init(
                        driveID: child.id,
                        size: child.size ?? -1,
                        modified: child.modifiedTime ?? .distantPast,
                        md5: child.md5Checksum
                    )
                }
            }
        }
        return index
    }
}

/// Collects progress from parallel uploads and passes it on at most ~5 times a second.
final class ProgressReporter: Sendable {
    private struct State {
        var progress = BackupProgress(phase: .starting)
        var inFlight: [UUID: Int64] = [:]
        var finishedBytes: Int64 = 0
        var lastSent = Date.distantPast
    }

    private let state = Mutex(State())
    private let handler: @Sendable (BackupProgress) -> Void

    init(_ handler: @escaping @Sendable (BackupProgress) -> Void) {
        self.handler = handler
    }

    func update(_ change: (inout BackupProgress) -> Void) {
        let snapshot: BackupProgress? = state.withLock { state in
            let oldPhase = state.progress.phase
            change(&state.progress)
            state.progress.bytesUploaded = state.finishedBytes + state.inFlight.values.reduce(0, +)
            let now = Date.now
            guard state.progress.phase != oldPhase || now.timeIntervalSince(state.lastSent) > 0.2 else { return nil }
            state.lastSent = now
            return state.progress
        }
        if let snapshot { handler(snapshot) }
    }

    func byteTracker() -> ByteTracker {
        ByteTracker(reporter: self, id: UUID())
    }

    fileprivate func setBytes(_ bytes: Int64, for id: UUID) {
        state.withLock { $0.inFlight[id] = bytes }
        update { _ in }
    }

    fileprivate func finish(_ id: UUID, total: Int64) {
        state.withLock {
            $0.inFlight[id] = nil
            $0.finishedBytes += total
        }
        update { _ in }
    }

    struct ByteTracker: Sendable {
        let reporter: ProgressReporter
        let id: UUID

        func report(_ bytes: Int64) { reporter.setBytes(bytes, for: id) }
        func finish(total: Int64) { reporter.finish(id, total: total) }
    }
}
