import Foundation
import UniformTypeIdentifiers

/// A file or folder in Google Drive (Drive API v3 `File` resource, with the fields this app asks for).
public struct DriveFile: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var mimeType: String
    public var parents: [String]?
    public var size: Int64?
    public var modifiedTime: Date?
    public var md5Checksum: String?
    public var trashed: Bool?
    public var webViewLink: String?
    public var appProperties: [String: String]?
    public var shortcutDetails: ShortcutDetails?
    public var ownedByMe: Bool?

    public struct ShortcutDetails: Codable, Sendable, Hashable {
        public var targetId: String
        public var targetMimeType: String?

        public init(targetId: String, targetMimeType: String?) {
            self.targetId = targetId
            self.targetMimeType = targetMimeType
        }
    }

    /// The fields requested for every file, so all calls return the same shape.
    public static let fields = "id,name,mimeType,parents,size,modifiedTime,md5Checksum,trashed,webViewLink,appProperties,shortcutDetails,ownedByMe"

    public init(
        id: String,
        name: String,
        mimeType: String,
        parents: [String]? = nil,
        size: Int64? = nil,
        modifiedTime: Date? = nil,
        md5Checksum: String? = nil,
        trashed: Bool? = nil,
        webViewLink: String? = nil,
        appProperties: [String: String]? = nil,
        shortcutDetails: ShortcutDetails? = nil,
        ownedByMe: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.parents = parents
        self.size = size
        self.modifiedTime = modifiedTime
        self.md5Checksum = md5Checksum
        self.trashed = trashed
        self.webViewLink = webViewLink
        self.appProperties = appProperties
        self.shortcutDetails = shortcutDetails
        self.ownedByMe = ownedByMe
    }

    enum CodingKeys: String, CodingKey {
        case id, name, mimeType, parents, size, modifiedTime, md5Checksum, trashed, webViewLink, appProperties, shortcutDetails, ownedByMe
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
        parents = try c.decodeIfPresent([String].self, forKey: .parents)
        size = try c.decodeInt64String(forKey: .size)
        modifiedTime = try c.decodeIfPresent(Date.self, forKey: .modifiedTime)
        md5Checksum = try c.decodeIfPresent(String.self, forKey: .md5Checksum)
        trashed = try c.decodeIfPresent(Bool.self, forKey: .trashed)
        webViewLink = try c.decodeIfPresent(String.self, forKey: .webViewLink)
        appProperties = try c.decodeIfPresent([String: String].self, forKey: .appProperties)
        shortcutDetails = try c.decodeIfPresent(ShortcutDetails.self, forKey: .shortcutDetails)
        ownedByMe = try c.decodeIfPresent(Bool.self, forKey: .ownedByMe)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(mimeType, forKey: .mimeType)
        try c.encodeIfPresent(parents, forKey: .parents)
        try c.encodeIfPresent(size.map(String.init), forKey: .size)
        try c.encodeIfPresent(modifiedTime, forKey: .modifiedTime)
        try c.encodeIfPresent(md5Checksum, forKey: .md5Checksum)
        try c.encodeIfPresent(trashed, forKey: .trashed)
        try c.encodeIfPresent(webViewLink, forKey: .webViewLink)
        try c.encodeIfPresent(appProperties, forKey: .appProperties)
        try c.encodeIfPresent(shortcutDetails, forKey: .shortcutDetails)
        try c.encodeIfPresent(ownedByMe, forKey: .ownedByMe)
    }
}

public extension DriveFile {
    var isFolder: Bool { mimeType == DriveMimeType.folder }
    var isShortcut: Bool { mimeType == DriveMimeType.shortcut }

    /// Google Docs, Sheets, Slides and similar files, which have no file contents of their own.
    var isGoogleWorkspaceFile: Bool {
        mimeType.hasPrefix(DriveMimeType.googlePrefix) && !isFolder && !isShortcut
    }

    /// The folder to open when this item is double-clicked: itself, or a shortcut's target folder.
    var browsableFolderID: String? {
        if isFolder { return id }
        if isShortcut, shortcutDetails?.targetMimeType == DriveMimeType.folder { return shortcutDetails?.targetId }
        return nil
    }

    /// The format a Google Docs/Sheets/Slides file is converted to when downloaded.
    var exportFormat: DriveMimeType.ExportFormat? { DriveMimeType.exportFormat(for: mimeType) }

    /// Whether this item's contents can be downloaded (directly or by exporting).
    var isDownloadable: Bool {
        if browsableFolderID != nil { return true }
        if isShortcut { return false }
        if isGoogleWorkspaceFile { return exportFormat != nil }
        return true
    }

    /// The file name to use on the Mac, sanitized for local paths and adding the export extension for Google files.
    var localFileName: String {
        let safe = Self.sanitizedLocalName(name)
        guard let format = exportFormat else { return safe }
        let ext = (safe as NSString).pathExtension.lowercased()
        return ext == format.fileExtension ? safe : "\(safe).\(format.fileExtension)"
    }

    /// A safe single-segment local folder name for this item.
    var safeLocalName: String {
        Self.sanitizedLocalName(name)
    }

    /// Converts a Drive item name (which may contain `/` or `..`) into a safe macOS filename component.
    static func sanitizedLocalName(_ raw: String) -> String {
        var cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = "Untitled"
        }
        return cleaned
    }
}

public enum DriveMimeType {
    public static let folder = "application/vnd.google-apps.folder"
    public static let shortcut = "application/vnd.google-apps.shortcut"
    public static let googlePrefix = "application/vnd.google-apps."

    public struct ExportFormat: Sendable, Hashable {
        public let mimeType: String
        public let fileExtension: String
    }

    public static func exportFormat(for mimeType: String) -> ExportFormat? {
        switch mimeType {
        case "application/vnd.google-apps.document":
            ExportFormat(mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", fileExtension: "docx")
        case "application/vnd.google-apps.spreadsheet":
            ExportFormat(mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", fileExtension: "xlsx")
        case "application/vnd.google-apps.presentation":
            ExportFormat(mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation", fileExtension: "pptx")
        case "application/vnd.google-apps.drawing":
            ExportFormat(mimeType: "application/pdf", fileExtension: "pdf")
        default:
            nil
        }
    }

    /// A Finder-style "Kind" for Google's own types; nil for ordinary files.
    public static func kindDescription(for mimeType: String) -> String? {
        switch mimeType {
        case folder: "Folder"
        case shortcut: "Shortcut"
        case "application/vnd.google-apps.document": "Google Docs"
        case "application/vnd.google-apps.spreadsheet": "Google Sheets"
        case "application/vnd.google-apps.presentation": "Google Slides"
        case "application/vnd.google-apps.drawing": "Google Drawings"
        case "application/vnd.google-apps.form": "Google Forms"
        case "application/vnd.google-apps.site": "Google Sites"
        case "application/vnd.google-apps.map": "Google My Maps"
        case "application/vnd.google-apps.jam": "Jamboard"
        case "application/vnd.google-apps.script": "Apps Script"
        default: nil
        }
    }

    /// The MIME type to send when uploading a local file.
    public static func forUpload(_ url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// Account details shown in the sidebar and Settings.
public struct DriveAbout: Codable, Sendable, Hashable {
    public struct User: Codable, Sendable, Hashable {
        public var displayName: String?
        public var emailAddress: String?
        public var photoLink: String?
    }

    public struct StorageQuota: Codable, Sendable, Hashable {
        /// Nil means the account has unlimited storage.
        public var limit: Int64?
        public var usage: Int64?
        public var usageInDrive: Int64?
        public var usageInDriveTrash: Int64?

        enum CodingKeys: String, CodingKey { case limit, usage, usageInDrive, usageInDriveTrash }

        public init(limit: Int64?, usage: Int64?, usageInDrive: Int64? = nil, usageInDriveTrash: Int64? = nil) {
            self.limit = limit
            self.usage = usage
            self.usageInDrive = usageInDrive
            self.usageInDriveTrash = usageInDriveTrash
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            limit = try c.decodeInt64String(forKey: .limit)
            usage = try c.decodeInt64String(forKey: .usage)
            usageInDrive = try c.decodeInt64String(forKey: .usageInDrive)
            usageInDriveTrash = try c.decodeInt64String(forKey: .usageInDriveTrash)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(limit.map(String.init), forKey: .limit)
            try c.encodeIfPresent(usage.map(String.init), forKey: .usage)
            try c.encodeIfPresent(usageInDrive.map(String.init), forKey: .usageInDrive)
            try c.encodeIfPresent(usageInDriveTrash.map(String.init), forKey: .usageInDriveTrash)
        }
    }

    public var user: User
    public var storageQuota: StorageQuota

    public init(user: User, storageQuota: StorageQuota) {
        self.user = user
        self.storageQuota = storageQuota
    }
}

struct DriveFileList: Decodable {
    var nextPageToken: String?
    var files: [DriveFile]
}

/// JSON settings matching Drive's RFC 3339 timestamps.
enum DriveJSON {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = parseDate(string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unrecognized date \(string)")
            }
            return date
        }
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatDate(date))
        }
        return encoder
    }

    static func parseDate(_ string: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) { return date }
        return try? Date.ISO8601FormatStyle().parse(string)
    }

    static func formatDate(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}

extension KeyedDecodingContainer {
    /// Drive sends 64-bit numbers as strings.
    func decodeInt64String(forKey key: Key) throws -> Int64? {
        if let string = try? decodeIfPresent(String.self, forKey: key) { return Int64(string) }
        return try? decodeIfPresent(Int64.self, forKey: key)
    }
}
