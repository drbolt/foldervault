import Foundation
import FolderVaultCore

/// Where the app keeps its own data: ~/Library/Application Support/FolderVault.
enum AppPaths {
    static let support: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "FolderVault", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static var indexes: URL { support.appending(path: "Indexes", directoryHint: .isDirectory) }
    static var store: URL { support.appending(path: "FolderVault.store") }
    static var resumableUploads: URL { support.appending(path: "ResumableUploads.json") }
}

/// Settings keys, shared by `@AppStorage` in views and by code that runs outside views.
enum Preferences {
    static let showHiddenFiles = "showHiddenFiles"
    static let foldersOnTop = "foldersOnTop"
    static let notifyOnSuccess = "notifyOnSuccess"
    static let pauseSchedules = "pauseSchedules"
    static let extraExclusions = "extraExclusions"
    static let safetyPercent = "safetyPercent"
    static let safetyCount = "safetyCount"
    static let parallelTransfers = "parallelTransfers"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            foldersOnTop: true,
            notifyOnSuccess: true,
            safetyPercent: 20,
            safetyCount: 500,
            parallelTransfers: 4,
            extraExclusions: "",
        ])
    }

    /// Patterns skipped by every backup, on top of macOS housekeeping files.
    static var exclusions: [String] {
        lines(UserDefaults.standard.string(forKey: extraExclusions) ?? "")
    }

    static var safetyLimits: DeletionSafetyLimits {
        let defaults = UserDefaults.standard
        return DeletionSafetyLimits(
            fraction: Double(defaults.integer(forKey: safetyPercent)) / 100,
            minimumCount: 10,
            absoluteCount: max(defaults.integer(forKey: safetyCount), 1)
        )
    }

    static var parallel: Int { min(max(UserDefaults.standard.integer(forKey: parallelTransfers), 1), 8) }
    static var showsHiddenFiles: Bool { UserDefaults.standard.bool(forKey: showHiddenFiles) }
    static var keepsFoldersOnTop: Bool { UserDefaults.standard.bool(forKey: foldersOnTop) }

    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

enum Formatting {
    static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }

    /// Binary (1024-based) byte count matching Google Drive's storage quota display (e.g. 15 GB, 2 TB).
    static func driveStorage(_ count: Int64) -> String {
        if count <= 0 { return "0 KB" }
        return count.formatted(.byteCount(style: .binary))
    }

    /// Finder-style dates: "Today at 3:41 PM", "Yesterday at 9:02 AM", or "Nov 3, 2026 at 8:15 AM".
    static func date(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today at \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday at \(time)" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func relative(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }

    static func duration(from start: Date, to end: Date) -> String {
        let seconds = max(end.timeIntervalSince(start), 0)
        if seconds < 60 { return "\(Int(seconds)) s" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    /// "~/Documents/Taxes" instead of "/Users/name/Documents/Taxes".
    static func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}
