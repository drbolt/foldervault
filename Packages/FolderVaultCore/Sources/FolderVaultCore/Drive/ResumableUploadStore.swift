import Foundation

/// Remembers in-progress resumable upload sessions on disk, so a large upload
/// interrupted by quitting, sleep, or a lost connection continues where it stopped.
/// Google keeps a session for about a week; older entries are dropped.
public actor ResumableUploadStore {
    private struct Entry: Codable {
        var sessionURL: URL
        var created: Date
    }

    private let fileURL: URL?
    private var entries: [String: Entry]
    private static let maxAge: TimeInterval = 6 * 24 * 60 * 60

    /// Pass nil to keep sessions in memory only.
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = saved.filter { Date.now.timeIntervalSince($0.value.created) < Self.maxAge }
        } else {
            entries = [:]
        }
    }

    public static func key(path: String, size: Int64, modified: Date, target: String) -> String {
        "\(path)|\(size)|\(modified.timeIntervalSince1970)|\(target)"
    }

    public func session(for key: String) -> URL? {
        guard let entry = entries[key] else { return nil }
        guard Date.now.timeIntervalSince(entry.created) < Self.maxAge else {
            remove(key)
            return nil
        }
        return entry.sessionURL
    }

    public func save(_ sessionURL: URL, for key: String) {
        entries[key] = Entry(sessionURL: sessionURL, created: .now)
        persist()
    }

    public func remove(_ key: String) {
        guard entries.removeValue(forKey: key) != nil else { return }
        persist()
    }

    private func persist() {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
