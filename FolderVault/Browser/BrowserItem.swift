import Foundation
import UniformTypeIdentifiers
import FolderVaultCore

enum PaneSide: String, Codable, Sendable {
    case local, drive
}

/// What a browser pane is showing.
enum PaneLocation: Hashable, Sendable {
    case local(URL)
    case driveFolder(id: String, name: String)
    case sharedWithMe

    static let myDrive = PaneLocation.driveFolder(id: "root", name: "My Drive")
    static var home: PaneLocation { .local(FileManager.default.homeDirectoryForCurrentUser) }

    var title: String {
        switch self {
        case .local(let url): FileManager.default.displayName(atPath: url.path)
        case .driveFolder(_, let name): name
        case .sharedWithMe: "Shared with me"
        }
    }

    var localURL: URL? {
        if case .local(let url) = self { return url }
        return nil
    }

    var driveFolderID: String? {
        if case .driveFolder(let id, _) = self { return id }
        return nil
    }

    /// "Shared with me" is a list, not a folder, so nothing can be dropped into it.
    var acceptsDrops: Bool {
        if case .sharedWithMe = self { return false }
        return true
    }
}

/// One row in a browser pane: a file or folder on the Mac or in Drive.
struct BrowserItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isFolder: Bool
    let size: Int64?
    let modified: Date?
    let kind: String
    let localURL: URL?
    let driveFile: DriveFile?

    var side: PaneSide { localURL != nil ? .local : .drive }
    var sortSize: Int64 { size ?? -1 }
    var sortDate: Date { modified ?? .distantPast }
    /// The true filename used when renaming (preserves hidden extensions and `.app` suffixes on local items).
    var editableName: String { localURL?.lastPathComponent ?? name }

    /// Where double-clicking this item goes, if it's a folder.
    var folderLocation: PaneLocation? {
        guard isFolder else { return nil }
        if let localURL { return .local(localURL) }
        if let folderID = driveFile?.browsableFolderID { return .driveFolder(id: folderID, name: name) }
        return nil
    }

    init(localURL url: URL, values: URLResourceValues) {
        let isPackage = values.isPackage ?? false
        let isFolder = (values.isDirectory ?? false) && !isPackage
        id = url.path
        name = values.localizedName ?? url.lastPathComponent
        self.isFolder = isFolder
        size = isFolder || isPackage ? nil : values.fileSize.map(Int64.init)
        modified = values.contentModificationDate
        kind = values.localizedTypeDescription ?? (isFolder ? "Folder" : "Document")
        localURL = url
        driveFile = nil
    }

    init(driveFile file: DriveFile) {
        id = file.id
        name = file.name
        isFolder = file.browsableFolderID != nil
        size = file.isFolder ? nil : file.size
        modified = file.modifiedTime
        kind = DriveMimeType.kindDescription(for: file.mimeType)
            ?? UTType(mimeType: file.mimeType)?.localizedDescription
            ?? UTType(filenameExtension: (file.name as NSString).pathExtension)?.localizedDescription
            ?? "Document"
        localURL = nil
        driveFile = file
    }
}

enum LocalFileError: LocalizedError {
    case invalidName

    var errorDescription: String? {
        switch self {
        case .invalidName:
            "Names can't be empty, “.”, “..”, or contain “/” or “:”."
        }
    }
}

/// File operations for the Mac pane. These run off the main thread.
enum LocalFileSystem {
    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey,
        .localizedTypeDescriptionKey, .localizedNameKey,
    ]

    static func validateName(_ name: String) throws {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains(":"),
              !name.contains("\0") else {
            throw LocalFileError.invalidName
        }
    }

    static func list(_ folder: URL, showHidden: Bool) async throws -> [BrowserItem] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: keys,
            options: showHidden ? [] : [.skipsHiddenFiles]
        )
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return BrowserItem(localURL: url, values: values)
        }
    }

    static func availableSpace(at folder: URL) async -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func createFolder(named name: String, in folder: URL) async throws -> URL {
        try validateName(name)
        let url = uniqueURL(named: name, in: folder)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func rename(_ url: URL, to name: String) async throws -> URL {
        try validateName(name)
        let destination = url.deletingLastPathComponent().appending(path: name)
        if FileManager.default.fileExists(atPath: destination.path) {
            // Allow case-only renames (e.g. "report.pdf" → "Report.pdf") on case-insensitive APFS
            // by checking whether both URLs point to the exact same underlying file.
            let sourceID = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let destID = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let sameFile = sourceID != nil && sourceID == destID
            if !sameFile {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
            }
        }
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    /// Moves items into a folder, skipping ones already there or that would go inside themselves.
    static func move(_ urls: [URL], into folder: URL) async throws {
        for url in urls {
            let source = url.standardizedFileURL
            let target = folder.standardizedFileURL
            // Compare paths, not URLs: URL equality treats "/a/b/" and "/a/b" as different.
            if source.deletingLastPathComponent().path == target.path { continue }
            if target.path == source.path || target.path.hasPrefix(source.path + "/") { continue }
            let destination = target.appending(path: source.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
            }
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    /// Copies items into a folder, adding " 2", " 3"… to names that are taken.
    static func copy(_ urls: [URL], into folder: URL) async throws {
        for url in urls {
            try FileManager.default.copyItem(at: url, to: uniqueURL(named: url.lastPathComponent, in: folder))
        }
    }

    static func trash(_ urls: [URL]) async throws {
        for url in urls {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// "Report.pdf" → "Report 2.pdf" if needed, the way Finder names copies.
    static func uniqueURL(named name: String, in folder: URL) -> URL {
        var candidate = folder.appending(path: name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            candidate = folder.appending(path: numbered)
            number += 1
        }
        return candidate
    }
}
