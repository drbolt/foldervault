import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FolderVaultCore

/// The Finder icon for a Mac file, or a matching system icon for a Drive file.
struct FileIcon: View {
    let item: BrowserItem

    var body: some View {
        if let url = item.localURL {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .scaledToFit()
        } else if item.driveFile?.isShortcut == true, item.driveFile?.browsableFolderID != nil {
            ZStack(alignment: .bottomLeading) {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder))
                    .resizable()
                    .scaledToFit()
                Image(systemName: "arrow.up.forward.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 8, height: 8)
                    .foregroundStyle(.secondary, .background)
            }
        } else if let symbol = googleSymbol {
            Image(systemName: symbol.name)
                .resizable()
                .scaledToFit()
                .foregroundStyle(symbol.color)
                .padding(1)
        } else {
            Image(nsImage: NSWorkspace.shared.icon(for: contentType))
                .resizable()
                .scaledToFit()
        }
    }

    private var contentType: UTType {
        guard let file = item.driveFile else { return .data }
        if item.isFolder { return .folder }
        return UTType(mimeType: file.mimeType)
            ?? UTType(filenameExtension: (file.name as NSString).pathExtension)
            ?? .data
    }

    /// Google's own file types have no Mac icon, so they get a symbol in a system color.
    private var googleSymbol: (name: String, color: Color)? {
        switch item.driveFile?.mimeType {
        case "application/vnd.google-apps.document": ("doc.text.fill", .blue)
        case "application/vnd.google-apps.spreadsheet": ("tablecells.fill", .green)
        case "application/vnd.google-apps.presentation": ("play.rectangle.fill", .orange)
        case "application/vnd.google-apps.drawing": ("pencil.and.scribble", .red)
        case "application/vnd.google-apps.form": ("list.bullet.rectangle.fill", .purple)
        case DriveMimeType.shortcut: ("arrow.up.forward.square.fill", .secondary)
        case let type? where type.hasPrefix(DriveMimeType.googlePrefix) && type != DriveMimeType.folder: ("doc.fill", .secondary)
        default: nil
        }
    }
}
