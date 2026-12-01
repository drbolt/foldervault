import CryptoKit
import Foundation

/// What a backup last put in Drive: each relative path and the Drive item that holds it.
/// Comparing this to the source folder tells the engine what changed without listing Drive every time.
public struct BackupIndex: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Hashable {
        public var driveID: String
        /// -1 means "unknown; upload again".
        public var size: Int64
        public var modified: Date
        public var md5: String?

        public init(driveID: String, size: Int64, modified: Date, md5: String?) {
            self.driveID = driveID
            self.size = size
            self.modified = modified
            self.md5 = md5
        }
    }

    public var rootFolderID: String?
    /// Relative folder path → Drive folder ID. "" is the backup's top folder.
    public var folders: [String: String]
    public var files: [String: Entry]

    public init(rootFolderID: String? = nil, folders: [String: String] = [:], files: [String: Entry] = [:]) {
        self.rootFolderID = rootFolderID
        self.folders = folders
        self.files = files
        if let rootFolderID { self.folders[""] = rootFolderID }
    }

    public var isEmpty: Bool { files.isEmpty && folders.count <= 1 }

    /// Forgets a folder and everything inside it.
    public mutating func removeFolder(_ path: String) {
        folders[path] = nil
        folders = folders.filter { !BackupPath.isInside($0.key, folder: path) }
        files = files.filter { !BackupPath.isInside($0.key, folder: path) }
    }
}

/// Saves each backup's index between runs.
public protocol IndexStoring: Sendable {
    func load(jobID: UUID) async throws -> BackupIndex?
    func save(_ index: BackupIndex, jobID: UUID) async throws
    func delete(jobID: UUID) async throws
}

/// One JSON file per backup in the app's support folder.
public actor FileIndexStore: IndexStoring {
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private func url(for jobID: UUID) -> URL {
        directory.appending(path: "\(jobID.uuidString).json")
    }

    public func load(jobID: UUID) throws -> BackupIndex? {
        let url = url(for: jobID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(BackupIndex.self, from: Data(contentsOf: url))
    }

    public func save(_ index: BackupIndex, jobID: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(index).write(to: url(for: jobID), options: .atomic)
    }

    public func delete(jobID: UUID) throws {
        let url = url(for: jobID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func deleteAll() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

/// For tests.
public actor MemoryIndexStore: IndexStoring {
    public private(set) var indexes: [UUID: BackupIndex] = [:]

    public init() {}

    public func load(jobID: UUID) -> BackupIndex? { indexes[jobID] }
    public func save(_ index: BackupIndex, jobID: UUID) { indexes[jobID] = index }
    public func delete(jobID: UUID) { indexes[jobID] = nil }
}

public enum FileHasher {
    /// The MD5 of a file's contents as lowercase hex, the same form Drive reports in `md5Checksum`.
    public static func md5(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
