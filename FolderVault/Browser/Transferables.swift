import CoreTransferable
import Foundation
import Synchronization
import UniformTypeIdentifiers
import FolderVaultCore

extension UTType {
    /// Declared in Info.plist. Carries a dragged row between the two panes.
    static let folderVaultItem = UTType(exportedAs: (Bundle.main.bundleIdentifier ?? "com.chase.FolderVault") + ".item")
}

/// A row being dragged. Inside the app it travels as itself; dragged to Finder, a Mac file
/// travels as its file URL and a Drive file is downloaded when you drop it.
struct DraggedItem: Codable, Sendable, Transferable {
    var side: PaneSide
    var name: String
    var isFolder: Bool
    var localPath: String?
    var driveFile: DriveFile?

    init(_ item: BrowserItem) {
        side = item.side
        name = item.name
        isFolder = item.isFolder
        localPath = item.localURL?.path
        driveFile = item.driveFile
    }

    var localURL: URL? { localPath.map { URL(filePath: $0) } }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .folderVaultItem)
        ProxyRepresentation { (item: DraggedItem) in item.localURL ?? URL(filePath: "/") }
            .exportingCondition { $0.localPath != nil }
        FileRepresentation(exportedContentType: .data) { item in try await DragExport.shared.export(item) }
            .exportingCondition { $0.driveFile?.isDownloadable == true && !$0.isFolder }
            .suggestedFileName { $0.driveFile?.localFileName ?? $0.name }
    }
}

/// Anything dropped on a pane: a row from this app, or files from Finder.
struct DropItem: Transferable, Sendable {
    var dragged: DraggedItem?
    var fileURL: URL?

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (item: DraggedItem) in DropItem(dragged: item) })
        ProxyRepresentation(importing: { (url: URL) in DropItem(fileURL: url.isFileURL ? url : nil) })
    }
}

/// Downloads a Drive file to a temporary folder when it's dropped on Finder.
final class DragExport: Sendable {
    static let shared = DragExport()
    private let drive = Mutex<DriveClient?>(nil)

    func setDrive(_ client: DriveClient?) {
        drive.withLock { $0 = client }
    }

    func export(_ item: DraggedItem) async throws -> SentTransferredFile {
        guard let client = drive.withLock({ $0 }), let file = item.driveFile else { throw DriveError.notSignedIn }
        let folder = FileManager.default.temporaryDirectory.appending(path: "FolderVault-Drag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: file.localFileName)
        try await client.download(file, to: destination)
        return SentTransferredFile(destination)
    }
}
