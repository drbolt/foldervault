import Foundation
import SwiftData
import FolderVaultCore

/// A folder on this Mac that's backed up to Google Drive.
@Model
final class BackupJob {
    @Attribute(.unique) var id: UUID
    var name: String
    /// A bookmark follows the folder if it's renamed or moved on the same disk.
    var sourceBookmark: Data?
    var sourcePath: String
    /// The Drive folder the backup's own folder goes in. Nil means this Mac's folder in "FolderVault Backups".
    var parentFolderID: String?
    var parentFolderPath: String
    /// The backup's own folder in Drive, set after the first run.
    var driveFolderID: String?

    var scheduleKind: String
    var intervalMinutes: Int
    var hour: Int
    var minute: Int
    var weekday: Int
    var isScheduleEnabled: Bool
    var exclusions: [String]

    var createdAt: Date
    var lastSuccessAt: Date?
    var lastAttemptAt: Date?
    var lastAttemptFailed: Bool
    var lastStatus: String?
    /// The outcome of the most recent finished attempt (nil on databases migrated from v1.2).
    var lastOutcomeRaw: String?

    init(name: String, sourceURL: URL, parentFolderID: String?, parentFolderPath: String, schedule: BackupSchedule) {
        id = UUID()
        self.name = name
        sourcePath = sourceURL.path
        sourceBookmark = try? sourceURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        self.parentFolderID = parentFolderID
        self.parentFolderPath = parentFolderPath
        scheduleKind = "manual"
        intervalMinutes = 60
        hour = 2
        minute = 0
        weekday = 1
        isScheduleEnabled = true
        exclusions = []
        createdAt = .now
        lastAttemptFailed = false
        lastOutcomeRaw = nil
        self.schedule = schedule
    }

    var schedule: BackupSchedule {
        get {
            switch scheduleKind {
            case "interval": .interval(minutes: intervalMinutes)
            case "daily": .daily(hour: hour, minute: minute)
            case "weekly": .weekly(weekday: weekday, hour: hour, minute: minute)
            default: .manual
            }
        }
        set {
            switch newValue {
            case .manual:
                scheduleKind = "manual"
            case .interval(let minutes):
                scheduleKind = "interval"
                intervalMinutes = minutes
            case .daily(let hour, let minute):
                scheduleKind = "daily"
                self.hour = hour
                self.minute = minute
            case .weekly(let weekday, let hour, let minute):
                scheduleKind = "weekly"
                self.weekday = weekday
                self.hour = hour
                self.minute = minute
            }
        }
    }

    /// When this backup should next run on its own, or nil if it's manual or paused.
    var dueDate: Date? {
        guard isScheduleEnabled else { return nil }
        return schedule.dueDate(lastSuccess: lastSuccessAt, lastAttempt: lastAttemptAt, lastAttemptFailed: lastAttemptFailed, created: createdAt)
    }

    func setSource(_ url: URL) {
        sourcePath = url.path
        sourceBookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Finds the source folder, following it if it was renamed or moved.
    /// Returns nil if it's gone (or its disk isn't connected).
    func resolvedSourceURL() -> URL? {
        if let sourceBookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: sourceBookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
               FileManager.default.fileExists(atPath: url.path) {
                if stale || url.path != sourcePath { setSource(url) }
                return url
            }
        }
        let url = URL(filePath: sourcePath, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var displayPath: String { Formatting.abbreviatedPath(sourcePath) }
    var drivePath: String { "\(parentFolderPath) › \(name)" }

    var lastOutcome: BackupRun.Status? {
        get { lastOutcomeRaw.flatMap(BackupRun.Status.init(rawValue:)) }
        set { lastOutcomeRaw = newValue?.rawValue }
    }

    /// True when the latest attempt failed or finished with errors (not when the user intentionally stopped it).
    var needsAttention: Bool {
        if let outcome = lastOutcome {
            return outcome == .failed || outcome == .partial
        }
        guard lastAttemptFailed, let attempt = lastAttemptAt else { return false }
        return attempt > (lastSuccessAt ?? .distantPast)
    }
}

/// One run of a backup, for the History view.
@Model
final class BackupRun {
    enum Status: String, Codable {
        case running, succeeded, partial, failed, cancelled

        var title: String {
            switch self {
            case .running: "Running"
            case .succeeded: "Succeeded"
            case .partial: "Finished with errors"
            case .failed: "Failed"
            case .cancelled: "Stopped"
            }
        }

        var symbol: String {
            switch self {
            case .running: "arrow.triangle.2.circlepath"
            case .succeeded: "checkmark.circle.fill"
            case .partial: "exclamationmark.triangle.fill"
            case .failed: "xmark.octagon.fill"
            case .cancelled: "stop.circle.fill"
            }
        }
    }

    @Attribute(.unique) var id: UUID
    var jobID: UUID
    var jobName: String
    var wasScheduled: Bool
    var startedAt: Date
    var finishedAt: Date?
    var statusRaw: String
    var summary: String
    var uploaded: Int
    var updated: Int
    var trashed: Int
    var bytesUploaded: Int64
    var errors: [String]
    var warnings: [String]

    init(jobID: UUID, jobName: String, wasScheduled: Bool) {
        id = UUID()
        self.jobID = jobID
        self.jobName = jobName
        self.wasScheduled = wasScheduled
        startedAt = .now
        statusRaw = Status.running.rawValue
        summary = ""
        uploaded = 0
        updated = 0
        trashed = 0
        bytesUploaded = 0
        errors = []
        warnings = []
    }

    var status: Status {
        get { Status(rawValue: statusRaw) ?? .failed }
        set { statusRaw = newValue.rawValue }
    }

    var durationSeconds: TimeInterval {
        guard let finishedAt else { return -1 }
        return max(finishedAt.timeIntervalSince(startedAt), 0)
    }

    var displayResult: String {
        status == .running ? "Running…" : summary
    }

    var startedByLabel: String {
        wasScheduled ? "Schedule" : "You"
    }
}
