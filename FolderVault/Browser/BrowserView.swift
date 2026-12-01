import SwiftUI
import FolderVaultCore

/// Your Mac on the left, Google Drive on the right.
struct BrowserView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var browser = app.browser
        @Bindable var active = app.browser.active

        HSplitView {
            FilePane(pane: browser.local)
                .frame(minWidth: 320, maxWidth: .infinity)
            Group {
                if app.isSignedIn {
                    FilePane(pane: browser.drive)
                } else {
                    DriveSignInView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity)
        }
        .searchable(
            text: $active.filter,
            placement: .toolbar,
            prompt: browser.activeSide == .local ? "Search This Folder" : "Search Google Drive"
        )
        .overlay(alignment: .bottom) {
            ActivityPill()
        }
        .navigationTitle(browser.active.location.title)
        .navigationSubtitle(browser.activeSide == .local ? "This Mac" : "Google Drive")
        .alert(
            browser.namePrompt?.title ?? "",
            isPresented: Binding(get: { browser.namePrompt != nil }, set: { if !$0 { browser.namePrompt = nil } }),
            presenting: browser.namePrompt
        ) { prompt in
            TextField("Name", text: $browser.namePromptText)
            Button(prompt.confirmTitle) { browser.confirmNamePrompt() }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Pick up changes made in Finder while FolderVault was in the background.
            browser.local.reload()
        }
    }
}

struct FilePane: View {
    @Environment(AppModel.self) private var app
    @Bindable var pane: PaneModel
    @State private var isDropTargeted = false

    private var browser: BrowserModel { app.browser }
    private var isActive: Bool { browser.activeSide == pane.side }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(pane: pane, isActive: isActive)
            Rectangle()
                .fill(isActive ? AnyShapeStyle(.tint.opacity(0.65)) : AnyShapeStyle(.separator))
                .frame(height: isActive ? 1.5 : 0.5)
            table
            Divider()
            PathBar(pane: pane)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.tint, lineWidth: 2)
                    .background(.tint.opacity(0.06), in: .rect(cornerRadius: 6))
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: pane.selection) {
            if !pane.selection.isEmpty { browser.activeSide = pane.side }
        }
    }

    private var table: some View {
        Table(of: BrowserItem.self, selection: $pane.selection, sortOrder: $pane.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                Label {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    FileIcon(item: item)
                        .frame(width: 16, height: 16)
                }
            }
            .width(min: 160, ideal: 280)

            TableColumn("Date Modified", value: \.sortDate) { item in
                Text(item.modified.map(Formatting.date) ?? "--")
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 160)

            TableColumn("Size", value: \.sortSize) { item in
                Text(item.size.map(Formatting.bytes) ?? "--")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 80)

            TableColumn("Kind", value: \.kind) { item in
                Text(item.kind)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 70, ideal: 130)
        } rows: {
            ForEach(pane.displayedItems) { item in
                TableRow(item)
                    .draggable(DraggedItem(item))
                    .dropDestination(for: DropItem.self) { drops in
                        // Dropping on a file drops into the folder being shown, like Finder.
                        browser.handleDrop(drops, onto: item.folderLocation ?? pane.location, side: pane.side)
                    }
            }
        }
        .contextMenu(forSelectionType: BrowserItem.ID.self) { ids in
            ItemContextMenu(pane: pane, items: pane.items(with: ids))
        } primaryAction: { ids in
            pane.open(ids)
        }
        .dropDestination(for: DropItem.self) { drops, _ in
            browser.handleDrop(drops, onto: pane.location, side: pane.side)
        } isTargeted: { targeted in
            isDropTargeted = targeted && pane.location.acceptsDrops
        }
        .overlay {
            overlay
                .contentShape(Rectangle())
                .onTapGesture { browser.activeSide = pane.side }
        }
    }

    @ViewBuilder private var overlay: some View {
        if let message = pane.errorMessage {
            ContentUnavailableView {
                Label("Can't Show This Folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { pane.reload() }
            }
        } else if pane.displayedItems.isEmpty, !pane.isLoading {
            if !pane.filter.isEmpty {
                ContentUnavailableView.search(text: pane.filter)
            } else if case .sharedWithMe = pane.location {
                ContentUnavailableView(
                    "Nothing Shared With You",
                    systemImage: "person.2",
                    description: Text("Files and folders shared with your Google account appear here.")
                )
            } else {
                ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text("Drag files here to add them."))
            }
        }
    }
}

private struct PaneHeader: View {
    @Environment(AppModel.self) private var app
    let pane: PaneModel
    let isActive: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: pane.side == .local ? "laptopcomputer" : "externaldrive.badge.icloud")
                .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            Menu {
                locations
            } label: {
                Text(pane.side == .local ? "This Mac" : "Google Drive")
                    .font(.headline)
                    .foregroundStyle(isActive ? .primary : .secondary)
            }
            .menuIndicator(.visible)
            .buttonStyle(.borderless)
            .fixedSize()

            Spacer()

            if pane.isLoading {
                ProgressView().controlSize(.small)
            }
            Button("Reload", systemImage: "arrow.clockwise") {
                app.browser.activeSide = pane.side
                pane.reload()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Reload")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(isActive ? AnyShapeStyle(.tint.opacity(0.06)) : AnyShapeStyle(.clear))
        .contentShape(Rectangle())
        .onTapGesture { app.browser.activeSide = pane.side }
    }

    private func go(_ destination: PaneLocation) {
        app.browser.activeSide = pane.side
        pane.navigate(to: destination)
    }

    @ViewBuilder private var locations: some View {
        if pane.side == .local {
            let home = FileManager.default.homeDirectoryForCurrentUser
            Button("Home", systemImage: "house") { go(.local(home)) }
            Button("Desktop", systemImage: "menubar.dock.rectangle") { go(.local(home.appending(path: "Desktop"))) }
            Button("Documents", systemImage: "doc") { go(.local(home.appending(path: "Documents"))) }
            Button("Downloads", systemImage: "arrow.down.circle") { go(.local(home.appending(path: "Downloads"))) }
            Divider()
            ForEach(Self.volumes, id: \.url) { volume in
                Button(volume.name, systemImage: volume.isInternal ? "internaldrive" : "externaldrive") {
                    go(.local(volume.url))
                }
            }
        } else {
            Button("My Drive", systemImage: "externaldrive.badge.icloud") { go(.myDrive) }
            Button("Shared with me", systemImage: "person.2") { go(.sharedWithMe) }
        }
    }

    private struct VolumeEntry {
        let url: URL
        let name: String
        let isInternal: Bool
    }

    private static var volumes: [VolumeEntry] {
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsRemovableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isInternal = url.path == "/" || (values?.volumeIsInternal == true && values?.volumeIsRemovable != true)
            return VolumeEntry(url: url, name: FileManager.default.displayName(atPath: url.path), isInternal: isInternal)
        }
    }
}

/// The breadcrumb bar at the bottom of each pane, like Finder's path bar.
private struct PathBar: View {
    @Environment(AppModel.self) private var app
    let pane: PaneModel

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(Array(pane.trail.enumerated()), id: \.offset) { index, location in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button(location.title) {
                            app.browser.activeSide = pane.side
                            pane.jump(toTrailIndex: index)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(index == pane.trail.count - 1 ? .primary : .secondary)
                    }
                    if pane.isSearchingDrive {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        Text("Search Results").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.trailing)

            Text(pane.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .contentShape(Rectangle())
        .onTapGesture { app.browser.activeSide = pane.side }
    }
}

private struct ItemContextMenu: View {
    @Environment(AppModel.self) private var app
    let pane: PaneModel
    let items: [BrowserItem]

    private var browser: BrowserModel { app.browser }

    private var canCopyToOtherPane: Bool {
        guard app.isSignedIn, browser.otherPaneDestinationName(for: pane.side) != nil else { return false }
        if pane.side == .drive {
            return items.contains { $0.driveFile?.isDownloadable == true }
        }
        return true
    }

    var body: some View {
        if items.isEmpty {
            Button("New Folder") { browser.beginNewFolder(in: pane.side) }
                .disabled(!pane.location.acceptsDrops)
            Button("Reload") { pane.reload() }
        } else {
            Button("Open") { pane.open(Set(items.map(\.id))) }
            if pane.side == .local {
                Button("Show in Finder") { browser.revealInFinder(items) }
            } else {
                Button("Open in Google Drive") { browser.openInBrowser(items) }
                    .disabled(!items.contains { $0.driveFile?.webViewLink != nil })
            }

            Divider()

            if let destination = browser.otherPaneDestinationName(for: pane.side), canCopyToOtherPane {
                Button(pane.side == .local ? "Upload to “\(destination)”" : "Download to “\(destination)”") {
                    browser.copyToOtherPane(items, from: pane.side)
                }
            }
            if pane.side == .local, items.count == 1, items[0].isFolder, let url = items[0].localURL {
                Button("Back Up This Folder…") { app.beginAddBackup(url) }
            }

            Divider()

            if items.count == 1 {
                Button("Rename…") { browser.beginRename(items[0]) }
            }
            Button("Get Info") {
                pane.selection = Set(items.map(\.id))
                browser.activeSide = pane.side
                app.showInspector = true
            }

            Divider()

            Button("Move to Trash", role: .destructive) { browser.trash(items) }
        }
    }
}
