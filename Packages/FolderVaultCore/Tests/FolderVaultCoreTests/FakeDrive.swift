import Foundation
@testable import FolderVaultCore

/// An in-memory Google Drive for engine tests.
actor FakeDrive: DriveAPI {
    private(set) var items: [String: DriveFile] = [:]
    private(set) var contents: [String: Data] = [:]
    private(set) var uploads = 0
    private(set) var updates = 0
    private(set) var trashCalls = 0
    private(set) var foldersCreated = 0
    private var nextID = 0

    init() {
        items["root"] = DriveFile(id: "root", name: "My Drive", mimeType: DriveMimeType.folder)
    }

    private func makeID() -> String {
        nextID += 1
        return "id\(nextID)"
    }

    func file(id: String) throws -> DriveFile {
        guard let file = items[id] else { throw DriveError.http(status: 404, reason: "notFound", message: "File not found") }
        return file
    }

    func children(ofFolder folderID: String) -> [DriveFile] {
        items.values.filter { $0.parents?.contains(folderID) == true && $0.trashed != true }.sorted { $0.name < $1.name }
    }

    func createFolder(name: String, parentID: String, appProperties: [String: String]) throws -> DriveFile {
        guard items[parentID] != nil else { throw DriveError.http(status: 404, reason: "notFound", message: "Parent not found") }
        let folder = DriveFile(id: makeID(), name: name, mimeType: DriveMimeType.folder, parents: [parentID], appProperties: appProperties)
        items[folder.id] = folder
        foldersCreated += 1
        return folder
    }

    func upload(
        fileAt url: URL,
        name: String,
        parentID: String?,
        replacing fileID: String?,
        modifiedTime: Date?,
        appProperties: [String: String],
        progress: ByteProgress?
    ) throws -> DriveFile {
        let data = try Data(contentsOf: url)
        let md5 = try FileHasher.md5(of: url)
        progress?(Int64(data.count))
        if let fileID {
            guard var existing = items[fileID], existing.trashed != true else {
                throw DriveError.http(status: 404, reason: "notFound", message: "File not found")
            }
            existing.size = Int64(data.count)
            existing.md5Checksum = md5
            existing.modifiedTime = modifiedTime
            existing.name = name
            items[fileID] = existing
            contents[fileID] = data
            updates += 1
            return existing
        }
        guard let parentID, items[parentID] != nil else { throw DriveError.http(status: 404, reason: "notFound", message: "Parent not found") }
        let file = DriveFile(
            id: makeID(), name: name, mimeType: "application/octet-stream", parents: [parentID],
            size: Int64(data.count), modifiedTime: modifiedTime, md5Checksum: md5, appProperties: appProperties
        )
        items[file.id] = file
        contents[file.id] = data
        uploads += 1
        return file
    }

    func trash(fileID: String) throws {
        guard items[fileID] != nil else { throw DriveError.http(status: 404, reason: "notFound", message: "File not found") }
        items[fileID]?.trashed = true
        trashCalls += 1
    }

    /// Simulates someone trashing an item in the Drive website.
    func trashOutsideApp(_ id: String) {
        items[id]?.trashed = true
    }

    /// Every live item under `rootID`, as "path" → file, ignoring anything trashed or inside something trashed.
    func tree(under rootID: String) -> [String: DriveFile] {
        var result: [String: DriveFile] = [:]
        var queue = [("", rootID)]
        while let (path, id) = queue.popLast() {
            for child in children(ofFolder: id) {
                let childPath = path.isEmpty ? child.name : "\(path)/\(child.name)"
                result[childPath] = child
                if child.isFolder { queue.append((childPath, child.id)) }
            }
        }
        return result
    }

    func content(of id: String) -> String? {
        contents[id].flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// A temporary folder on disk that tests can fill with files.
struct TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "FolderVaultTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func write(_ path: String, _ text: String, modified: Date? = nil) throws {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
    }

    func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: true)
    }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: url.appending(path: path))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url)
    }
}
