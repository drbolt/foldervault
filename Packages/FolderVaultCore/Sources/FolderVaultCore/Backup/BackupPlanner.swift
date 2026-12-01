import Foundation

/// The work one backup run will do, worked out before anything is sent.
public struct BackupPlan: Sendable, Equatable {
    /// Folders to create in Drive, parents before children.
    public var foldersToCreate: [String] = []
    /// Files that aren't in Drive yet.
    public var filesToUpload: [String] = []
    /// Files whose size or date changed; uploaded as a new version of the same Drive file.
    public var filesToUpdate: [String] = []
    /// Same size but a different date: compared by checksum before deciding to upload.
    public var filesToVerify: [String] = []
    /// Files gone from the Mac whose Drive copy is trashed directly.
    public var filesToTrash: [String] = []
    /// Folders gone from the Mac. Only the top-most is trashed; its contents go with it.
    public var foldersToTrash: [String] = []
    /// Every file leaving the backup, including those inside trashed folders. Used for the safety check.
    public var removedFileCount = 0
    public var unchangedCount = 0

    public init() {}

    public var hasChanges: Bool {
        !foldersToCreate.isEmpty || !filesToUpload.isEmpty || !filesToUpdate.isEmpty
            || !filesToVerify.isEmpty || !filesToTrash.isEmpty || !foldersToTrash.isEmpty
    }
}

public enum BackupPlanner {
    /// Compares the source folder to the index. Dates within `tolerance` seconds count as equal,
    /// since Drive keeps modification times to the millisecond and the Mac to the nanosecond.
    public static func plan(local: LocalSnapshot, index: BackupIndex, tolerance: TimeInterval = 1) -> BackupPlan {
        var plan = BackupPlan()

        plan.foldersToCreate = local.folders
            .filter { !$0.isEmpty && index.folders[$0] == nil }
            .sorted { (BackupPath.depth(of: $0), $0) < (BackupPath.depth(of: $1), $1) }

        for (path, info) in local.files {
            guard let entry = index.files[path] else {
                plan.filesToUpload.append(path)
                continue
            }
            let sameDate = abs(entry.modified.timeIntervalSince(info.modified)) <= tolerance
            if entry.size != info.size || entry.size < 0 {
                plan.filesToUpdate.append(path)
            } else if !sameDate {
                plan.filesToVerify.append(path)
            } else {
                plan.unchangedCount += 1
            }
        }

        let removedFolders = Set(index.folders.keys.filter { !$0.isEmpty && !local.folders.contains($0) })
        func hasRemovedAncestor(_ path: String) -> Bool {
            var parent = BackupPath.parent(of: path)
            while !parent.isEmpty {
                if removedFolders.contains(parent) { return true }
                parent = BackupPath.parent(of: parent)
            }
            return false
        }
        plan.foldersToTrash = removedFolders.filter { !hasRemovedAncestor($0) }.sorted()

        for path in index.files.keys where local.files[path] == nil {
            plan.removedFileCount += 1
            if !hasRemovedAncestor(path) { plan.filesToTrash.append(path) }
        }

        plan.filesToUpload.sort()
        plan.filesToUpdate.sort()
        plan.filesToVerify.sort()
        plan.filesToTrash.sort()
        return plan
    }
}

/// When a run would remove a lot, it stops and asks first. The default asks when
/// more than 20% of backed-up files (and at least 10) would go, or 500 or more at once.
public struct DeletionSafetyLimits: Sendable, Equatable {
    public var fraction: Double
    public var minimumCount: Int
    public var absoluteCount: Int

    public init(fraction: Double = 0.2, minimumCount: Int = 10, absoluteCount: Int = 500) {
        self.fraction = fraction
        self.minimumCount = minimumCount
        self.absoluteCount = absoluteCount
    }

    public func requiresConfirmation(removing removed: Int, of total: Int) -> Bool {
        guard removed > 0, total > 0 else { return false }
        if removed >= absoluteCount { return true }
        return removed >= minimumCount && Double(removed) / Double(total) > fraction
    }
}
