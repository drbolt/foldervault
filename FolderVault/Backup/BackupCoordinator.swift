import Foundation
import Observation
import SwiftData
import FolderVaultCore

/// Starts backup runs, tracks their progress for the UI, and records the results.
@MainActor @Observable
final class BackupCoordinator {
    /// A run waiting for you to OK moving many files to Drive's trash.
    struct Approval: Identifiable {
        let id = UUID()
        let jobID: UUID
        let jobName: String
        let removing: Int
        let total: Int
        fileprivate let continuation: CheckedContinuation<Bool, Never>
    }

    static let backupsFolderName = "FolderVault Backups"
    static let backupsFolderTag = (key: "folderVaultRole", value: "backups")
    /// Marks the folder for one Mac inside "FolderVault Backups". The value is `ThisMac.id`.
    static let computerFolderTagKey = "folderVaultComputer"

    /// Where a backup goes unless you pick another folder: this Mac's folder in "FolderVault Backups".
    static var defaultDestinationPath: String { "My Drive › \(backupsFolderName) › \(ThisMac.name)" }

    private(set) var progress: [UUID: BackupProgress] = [:]
    private(set) var pendingApproval: Approval?
    private var queuedApprovals: [Approval] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Shared by backups that start together, so they don't each create the same folders.
    private var defaultFolderLookup: Task<String, any Error>?

    private let container: ModelContainer
    private let drive: DriveClient?
    private let notifier: Notifier
    let indexStore = FileIndexStore(directory: AppPaths.indexes)

    var onAuthenticationFailure: (() -> Void)?
    var onRunFinished: (() -> Void)?

    init(container: ModelContainer, drive: DriveClient?, notifier: Notifier) {
        self.container = container
        self.drive = drive
        self.notifier = notifier
    }

    var isAnyRunning: Bool { !tasks.isEmpty }
    func isRunning(_ jobID: UUID) -> Bool { tasks[jobID] != nil }

    /// Combined progress of every running backup, for the activity pill.
    var combinedProgress: BackupProgress? {
        guard !progress.isEmpty else { return nil }
        var combined = BackupProgress(phase: progress.count == 1 ? progress.values.first!.phase : .uploading)
        for item in progress.values {
            combined.completedItems += item.completedItems
            combined.totalItems += item.totalItems
            combined.bytesUploaded += item.bytesUploaded
            combined.totalBytes += item.totalBytes
            combined.currentItem = combined.currentItem ?? item.currentItem
        }
        return combined
    }

    func runAll(scheduled: Bool = false) {
        let jobs = (try? container.mainContext.fetch(FetchDescriptor<BackupJob>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        for job in jobs { run(job, scheduled: scheduled) }
    }

    func run(_ job: BackupJob, scheduled: Bool = false) {
        guard let drive, tasks[job.id] == nil else { return }
        let context = container.mainContext
        let jobID = job.id
        let jobName = job.name
        let record = BackupRun(jobID: jobID, jobName: jobName, wasScheduled: scheduled)
        context.insert(record)
        job.lastAttemptAt = .now
        try? context.save()

        guard let source = job.resolvedSourceURL() else {
            finish(jobID: jobID, runID: record.id, outcome: .failure(BackupError.sourceMissing(job.sourcePath)), parentID: nil)
            return
        }

        let existingParentID = job.parentFolderID
        let rootFolderID = job.driveFolderID
        let exclusions = job.exclusions + Preferences.exclusions
        let engine = BackupEngine(drive: drive, indexStore: indexStore, limits: Preferences.safetyLimits, concurrency: Preferences.parallel)
        progress[jobID] = BackupProgress(phase: .starting)

        tasks[jobID] = Task { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Backing up \(jobName) to Google Drive"
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }

            var parentID = existingParentID
            let outcome: Result<BackupResult, any Error>
            do {
                if parentID == nil {
                    guard let self else { throw BackupError.cancelled }
                    parentID = try await self.defaultFolderID(using: drive)
                }
                let snapshot = BackupJobSnapshot(
                    id: jobID, name: jobName, sourceURL: source, parentFolderID: parentID!,
                    rootFolderID: rootFolderID, exclusions: exclusions
                )
                let result = try await engine.run(
                    snapshot,
                    approveDeletions: { [weak self] removing, total in
                        await self?.askApproval(jobID: jobID, jobName: jobName, removing: removing, total: total) ?? false
                    },
                    progress: { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.tasks[jobID] != nil else { return }
                            self.progress[jobID] = update
                        }
                    }
                )
                outcome = .success(result)
            } catch {
                outcome = .failure(error)
            }
            self?.finish(jobID: jobID, runID: record.id, outcome: outcome, parentID: parentID)
        }
    }

    /// This Mac's folder in "FolderVault Backups", creating either folder if needed.
    private func defaultFolderID(using drive: DriveClient) async throws -> String {
        if let lookup = defaultFolderLookup { return try await lookup.value }
        let computerName = ThisMac.name
        let lookup = Task {
            let backups = try await drive.ensureFolder(named: Self.backupsFolderName, in: "root", taggedWith: Self.backupsFolderTag)
            let computer = try await drive.ensureFolder(
                named: computerName, in: backups.id,
                taggedWith: (key: Self.computerFolderTagKey, value: ThisMac.id)
            )
            // Found by its tag, so it may still have the Mac's old name.
            if computer.name != computerName {
                _ = try? await drive.rename(fileID: computer.id, to: computerName)
            }
            return computer.id
        }
        defaultFolderLookup = lookup
        defer { defaultFolderLookup = nil }
        return try await lookup.value
    }

    func cancel(_ jobID: UUID) {
        tasks[jobID]?.cancel()
        if let approval = pendingApproval, approval.jobID == jobID { resolve(approval, approve: false) }
        for approval in queuedApprovals where approval.jobID == jobID {
            approval.continuation.resume(returning: false)
            notifier.remove(identifier: "approval-\(approval.jobID)")
        }
        queuedApprovals.removeAll { $0.jobID == jobID }
    }

    func cancelAll() {
        for jobID in tasks.keys { cancel(jobID) }
    }

    /// Finalizes any runs left in `.running` state if the app quit or crashed mid-backup.
    func cleanupOrphanedRuns() {
        let runningRaw = BackupRun.Status.running.rawValue
        let descriptor = FetchDescriptor<BackupRun>(predicate: #Predicate { $0.statusRaw == runningRaw })
        guard let orphaned = try? container.mainContext.fetch(descriptor), !orphaned.isEmpty else { return }
        for run in orphaned where !isRunning(run.jobID) {
            run.status = .cancelled
            run.finishedAt = run.startedAt
            run.summary = "Interrupted"
        }
        try? container.mainContext.save()
    }

    /// Forgets what a backup uploaded, so its next run re-reads its folder in Drive.
    func forgetIndex(for jobID: UUID) async {
        try? await indexStore.delete(jobID: jobID)
    }

    // MARK: Approvals

    private func askApproval(jobID: UUID, jobName: String, removing: Int, total: Int) async -> Bool {
        progress[jobID]?.phase = .waitingForApproval
        notifier.post(
            title: "Approve changes to “\(jobName)”",
            body: "\(removing) of \(total) backed-up files are no longer on this Mac. Open FolderVault to move them to the trash in Google Drive or skip.",
            identifier: "approval-\(jobID)"
        )
        return await withCheckedContinuation { continuation in
            let approval = Approval(jobID: jobID, jobName: jobName, removing: removing, total: total, continuation: continuation)
            if pendingApproval == nil {
                pendingApproval = approval
            } else {
                queuedApprovals.append(approval)
            }
        }
    }

    func resolve(_ approval: Approval, approve: Bool) {
        guard pendingApproval?.id == approval.id else { return }
        pendingApproval = nil
        approval.continuation.resume(returning: approve)
        notifier.remove(identifier: "approval-\(approval.jobID)")
        guard !queuedApprovals.isEmpty else { return }
        // Give the closing dialog a moment before showing the next one.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if pendingApproval == nil, !queuedApprovals.isEmpty {
                pendingApproval = queuedApprovals.removeFirst()
            }
        }
    }

    /// Called when the approval dialog closes without a choice (for example, Esc).
    func dismissPendingApproval() {
        if let approval = pendingApproval { resolve(approval, approve: false) }
    }

    // MARK: Finishing

    private func finish(jobID: UUID, runID: UUID, outcome: Result<BackupResult, any Error>, parentID: String?) {
        tasks[jobID] = nil
        progress[jobID] = nil
        let context = container.mainContext
        let job = try? context.fetch(FetchDescriptor<BackupJob>(predicate: #Predicate { $0.id == jobID })).first
        let record = try? context.fetch(FetchDescriptor<BackupRun>(predicate: #Predicate { $0.id == runID })).first
        record?.finishedAt = .now

        switch outcome {
        case .success(let result):
            let runStatus: BackupRun.Status = result.errors.isEmpty ? .succeeded : .partial
            job?.driveFolderID = result.rootFolderID
            if job?.parentFolderID == nil, let parentID {
                job?.parentFolderID = parentID
                job?.parentFolderPath = Self.defaultDestinationPath
            }
            job?.lastSuccessAt = .now
            job?.lastAttemptFailed = false
            job?.lastOutcome = runStatus
            job?.lastStatus = result.summary
            record?.status = runStatus
            record?.summary = result.summary
            record?.uploaded = result.uploaded
            record?.updated = result.updated
            record?.trashed = result.trashed
            record?.bytesUploaded = result.bytesUploaded
            record?.errors = result.errors
            record?.warnings = result.warnings

            let name = job?.name ?? "Backup"
            if !result.errors.isEmpty {
                notifier.post(title: "“\(name)” finished with errors", body: "\(result.summary). See History for details.")
            } else if UserDefaults.standard.bool(forKey: Preferences.notifyOnSuccess), record?.wasScheduled == false || result.uploaded + result.updated + result.trashed > 0 {
                notifier.post(title: "“\(name)” is backed up", body: result.summary)
            }

        case .failure(let error):
            let cancelled = (error as? BackupError) == .cancelled
                || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            // A stopped or failed run waits a while before the scheduler tries again.
            job?.lastAttemptFailed = true
            job?.lastOutcome = cancelled ? .cancelled : .failed
            job?.lastStatus = cancelled ? "Stopped" : error.localizedDescription
            record?.status = cancelled ? .cancelled : .failed
            record?.summary = cancelled ? "Stopped" : error.localizedDescription
            record?.errors = cancelled ? [] : [error.localizedDescription]
            if !cancelled {
                notifier.post(title: "“\(job?.name ?? "Backup")” didn't finish", body: error.localizedDescription)
            }
            if let driveError = error as? DriveError, driveError == .reauthenticationRequired || driveError == .notSignedIn {
                onAuthenticationFailure?()
            }
        }

        try? context.save()
        onRunFinished?()
    }
}
