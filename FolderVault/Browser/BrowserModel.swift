import AppKit
import Observation
import FolderVaultCore

/// The two panes together, plus the actions that span them: drops, renames, new folders, trash.
@MainActor @Observable
final class BrowserModel {
    /// The "New Folder" or "Rename" text prompt.
    struct NamePrompt: Identifiable {
        enum Action {
            case newFolder(PaneSide, PaneLocation)
            case rename(BrowserItem)
        }

        let id = UUID()
        let action: Action

        var title: String {
            switch action {
            case .newFolder: "New Folder"
            case .rename(let item): "Rename “\(item.name)”"
            }
        }

        var confirmTitle: String {
            switch action {
            case .newFolder: "Create"
            case .rename: "Rename"
            }
        }
    }

    let local: PaneModel
    let drive: PaneModel
    var activeSide: PaneSide = .local
    var namePrompt: NamePrompt?
    var namePromptText = ""

    @ObservationIgnored private let client: DriveClient?
    @ObservationIgnored private let transfers: TransferQueue
    @ObservationIgnored var onError: ((any Error, String) -> Void)?
    @ObservationIgnored var onDriveMutation: (() -> Void)?

    init(drive client: DriveClient?, transfers: TransferQueue) {
        self.client = client
        self.transfers = transfers
        local = PaneModel(side: .local, drive: nil)
        drive = PaneModel(side: .drive, drive: client)
        local.reload()
    }

    var active: PaneModel { activeSide == .local ? local : drive }
    func pane(_ side: PaneSide) -> PaneModel { side == .local ? local : drive }

    /// The item shown in the inspector: the active pane's selection, if it's a single item.
    var inspectedItem: BrowserItem? {
        let selected = active.selectedItems
        return selected.count == 1 ? selected[0] : nil
    }

    func signedIn() { drive.reload() }
    func signedOut() {
        drive.clear()
        if activeSide == .drive { activeSide = .local }
    }

    func updateFoldersOnTop(_ value: Bool) {
        local.keepsFoldersOnTop = value
        drive.keepsFoldersOnTop = value
    }

    // MARK: Drag and drop

    /// Same pane: move. Across panes: upload or download a copy. From Finder: copy in or upload.
    @discardableResult
    func handleDrop(_ drops: [DropItem], onto target: PaneLocation, side: PaneSide) -> Bool {
        guard target.acceptsDrops else { return false }
        let fromApp = drops.compactMap(\.dragged)
        let fromFinder = drops.compactMap(\.fileURL).filter(\.isFileURL)
        guard !fromApp.isEmpty || !fromFinder.isEmpty else { return false }
        activeSide = side

        switch side {
        case .local:
            guard let folder = target.localURL else { return false }
            let moves = fromApp.filter { $0.side == .local }.compactMap(\.localURL)
            let downloads = fromApp.filter { $0.side == .drive }.compactMap(\.driveFile)
            if !downloads.isEmpty { transfers.download(downloads, to: folder) }
            guard !moves.isEmpty || !fromFinder.isEmpty else { return true }
            Task {
                if !moves.isEmpty {
                    do {
                        try await LocalFileSystem.move(moves, into: folder)
                    } catch {
                        onError?(error, "Couldn't move the items")
                    }
                }
                if !fromFinder.isEmpty {
                    do {
                        try await LocalFileSystem.copy(fromFinder, into: folder)
                    } catch {
                        onError?(error, "Couldn't copy the items")
                    }
                }
                local.reload()
            }

        case .drive:
            guard let folderID = target.driveFolderID else { return false }
            let moves = fromApp.filter { $0.side == .drive }.compactMap(\.driveFile)
            let uploads = fromApp.filter { $0.side == .local }.compactMap(\.localURL) + fromFinder
            if !uploads.isEmpty { transfers.upload(uploads, toFolderID: folderID, folderName: target.title) }
            guard !moves.isEmpty, let client else { return true }
            Task {
                do {
                    for file in moves where file.id != folderID && file.parents?.contains(folderID) != true {
                        _ = try await client.move(fileID: file.id, fromParents: file.parents ?? [], toParent: folderID)
                    }
                } catch {
                    onError?(error, "Couldn't move the items in Google Drive")
                }
                drive.refreshAfterMutation()
            }
        }
        return true
    }

    // MARK: Commands

    /// Copies the selection to whatever folder the other pane is showing.
    func copyToOtherPane(_ items: [BrowserItem], from side: PaneSide) {
        switch side {
        case .local:
            guard let folderID = drive.location.driveFolderID else { return }
            transfers.upload(items.compactMap(\.localURL), toFolderID: folderID, folderName: drive.location.title)
        case .drive:
            guard let folder = local.location.localURL else { return }
            transfers.download(items.compactMap(\.driveFile), to: folder)
        }
    }

    func otherPaneDestinationName(for side: PaneSide) -> String? {
        switch side {
        case .local: drive.location.driveFolderID != nil ? drive.location.title : nil
        case .drive: local.location.title
        }
    }

    func beginNewFolder(in side: PaneSide? = nil) {
        let pane = pane(side ?? activeSide)
        guard pane.location.acceptsDrops else { return }
        namePromptText = "untitled folder"
        namePrompt = NamePrompt(action: .newFolder(pane.side, pane.location))
    }

    func beginRename(_ item: BrowserItem) {
        namePromptText = item.editableName
        namePrompt = NamePrompt(action: .rename(item))
    }

    func confirmNamePrompt() {
        guard let prompt = namePrompt else { return }
        let name = namePromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        namePrompt = nil
        guard !name.isEmpty else { return }

        Task {
            do {
                switch prompt.action {
                case .newFolder(.local, let location):
                    guard let url = location.localURL else { return }
                    _ = try await LocalFileSystem.createFolder(named: name, in: url)
                    local.reload()
                case .newFolder(.drive, let location):
                    guard let folderID = location.driveFolderID, let client else { return }
                    _ = try await client.createFolder(name: name, parentID: folderID)
                    drive.refreshAfterMutation()
                case .rename(let item):
                    guard name != item.editableName else { return }
                    if let url = item.localURL {
                        _ = try await LocalFileSystem.rename(url, to: name)
                        local.reload()
                    } else if let file = item.driveFile, let client {
                        _ = try await client.rename(fileID: file.id, to: name)
                        drive.refreshAfterMutation()
                    }
                }
            } catch {
                onError?(error, "Couldn't \(prompt.confirmTitle.lowercased()) the item")
            }
        }
    }

    func trash(_ items: [BrowserItem]) {
        guard !items.isEmpty else { return }
        Task {
            do {
                let urls = items.compactMap(\.localURL)
                if !urls.isEmpty {
                    try await LocalFileSystem.trash(urls)
                    local.reload()
                }
                let files = items.compactMap(\.driveFile)
                if !files.isEmpty, let client {
                    for file in files { try await client.trash(fileID: file.id) }
                    drive.refreshAfterMutation()
                    onDriveMutation?()
                }
            } catch {
                onError?(error, "Couldn't move the items to the trash")
                local.reload()
                drive.refreshAfterMutation()
            }
        }
    }

    /// ⌘⌫ from the menu. When you're typing in a text field it deletes text instead of files.
    func trashSelection() {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
            textView.deleteToBeginningOfLine(nil)
            return
        }
        trash(active.selectedItems)
    }

    func revealInFinder(_ items: [BrowserItem]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.compactMap(\.localURL))
    }

    func openInBrowser(_ items: [BrowserItem]) {
        for item in items {
            if let link = item.driveFile?.webViewLink, let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }
    }

    /// Refreshes whichever pane shows the folder a transfer just finished in.
    func transferFinished(into destination: TransferQueue.Destination) {
        switch destination {
        case .local(let url) where local.location.localURL?.standardizedFileURL == url.standardizedFileURL:
            local.reload()
        case .drive(let folderID) where drive.location.driveFolderID == folderID:
            drive.reload()
        default:
            break
        }
    }
}
