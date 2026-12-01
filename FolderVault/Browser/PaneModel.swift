import AppKit
import Observation
import FolderVaultCore

/// One side of the browser: where it is, what's in it, what's selected, and its history.
@MainActor @Observable
final class PaneModel {
    private struct Snapshot {
        var location: PaneLocation
        var trail: [PaneLocation]
    }

    let side: PaneSide
    private(set) var location: PaneLocation
    /// The path bar: each folder from the top down to the current one.
    private(set) var trail: [PaneLocation]
    private(set) var items: [BrowserItem] = []
    private(set) var searchResults: [BrowserItem]?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var availableSpace: Int64?
    var selection: Set<BrowserItem.ID> = []
    var sortOrder = [KeyPathComparator(\BrowserItem.name, comparator: .localizedStandard)]
    /// The toolbar search text. The Mac pane filters the current folder; the Drive pane searches all of Drive.
    var filter = "" {
        didSet { if filter != oldValue { filterChanged() } }
    }
    var keepsFoldersOnTop: Bool = Preferences.keepsFoldersOnTop

    private var back: [Snapshot] = []
    private var forward: [Snapshot] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private let drive: DriveClient?
    @ObservationIgnored var onError: ((any Error) -> Void)?

    init(side: PaneSide, drive: DriveClient?) {
        self.side = side
        self.drive = drive
        let start: PaneLocation = side == .local ? .home : .myDrive
        location = start
        trail = side == .local ? Self.localTrail(for: FileManager.default.homeDirectoryForCurrentUser) : [start]
    }

    // MARK: Contents

    var displayedItems: [BrowserItem] {
        var list = searchResults ?? items
        if side == .local, !filter.isEmpty {
            list = list.filter { $0.name.localizedStandardContains(filter) }
        }
        list.sort(using: sortOrder)
        if keepsFoldersOnTop {
            list = list.filter(\.isFolder) + list.filter { !$0.isFolder }
        }
        return list
    }

    var selectedItems: [BrowserItem] {
        (searchResults ?? items).filter { selection.contains($0.id) }
    }

    func items(with ids: Set<BrowserItem.ID>) -> [BrowserItem] {
        (searchResults ?? items).filter { ids.contains($0.id) }
    }

    var isSearchingDrive: Bool { searchResults != nil }

    var statusText: String {
        let count = displayedItems.count
        var text = selection.isEmpty
            ? "\(count) \(count == 1 ? "item" : "items")"
            : "\(selection.count) of \(count) selected"
        if let availableSpace { text += ", \(Formatting.bytes(availableSpace)) available" }
        return text
    }

    func reload() {
        loadTask?.cancel()
        let location = location
        let drive = drive
        let showHidden = Preferences.showsHiddenFiles
        isLoading = true
        errorMessage = nil
        loadTask = Task { [weak self] in
            do {
                let loaded = try await Self.fetch(location, drive: drive, showHidden: showHidden)
                let space: Int64? = if let url = location.localURL { await LocalFileSystem.availableSpace(at: url) } else { nil }
                guard !Task.isCancelled, let self else { return }
                self.items = loaded
                self.availableSpace = space
                let ids = Set(loaded.map(\.id))
                self.selection = self.selection.filter { ids.contains($0) }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.items = []
                self.errorMessage = error.localizedDescription
                self.onError?(error)
            }
            self?.isLoading = false
        }
    }

    func clear() {
        loadTask?.cancel()
        searchTask?.cancel()
        searchGeneration &+= 1
        items = []
        searchResults = nil
        selection = []
        filter = ""
        errorMessage = nil
        isLoading = false
    }

    /// Refreshes visible contents after rename, move, or trash (including active Drive search results).
    func refreshAfterMutation() {
        if side == .drive, isSearchingDrive {
            runDriveSearch(debounced: false)
        }
        reload()
    }

    nonisolated private static func fetch(_ location: PaneLocation, drive: DriveClient?, showHidden: Bool) async throws -> [BrowserItem] {
        switch location {
        case .local(let url):
            return try await LocalFileSystem.list(url, showHidden: showHidden)
        case .driveFolder(let id, _):
            guard let drive else { throw DriveError.notSignedIn }
            return try await drive.children(ofFolder: id).map(BrowserItem.init(driveFile:))
        case .sharedWithMe:
            guard let drive else { throw DriveError.notSignedIn }
            return try await drive.sharedWithMe().map(BrowserItem.init(driveFile:))
        }
    }

    private func filterChanged() {
        guard side == .drive else { return }
        runDriveSearch(debounced: true)
    }

    private func runDriveSearch(debounced: Bool) {
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        let text = filter.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let drive else {
            searchResults = nil
            errorMessage = nil
            if loadTask == nil { isLoading = false }
            return
        }
        searchTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
            self.isLoading = true
            self.errorMessage = nil
            defer {
                if self.searchGeneration == generation {
                    self.isLoading = false
                }
            }
            do {
                let found = try await drive.search(name: text).map(BrowserItem.init(driveFile:))
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchResults = found
                let ids = Set(found.map(\.id))
                self.selection = self.selection.filter { ids.contains($0) }
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                guard !Task.isCancelled, self.searchGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
                self.onError?(error)
            }
        }
    }

    // MARK: Navigation

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }
    var canGoUp: Bool { trail.count > 1 }

    func navigate(to destination: PaneLocation) {
        guard destination != location else { return }
        back.append(Snapshot(location: location, trail: trail))
        forward.removeAll()
        show(destination, trail: trail(for: destination))
    }

    func goBack() {
        guard let previous = back.popLast() else { return }
        forward.append(Snapshot(location: location, trail: trail))
        show(previous.location, trail: previous.trail)
    }

    func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(Snapshot(location: location, trail: trail))
        show(next.location, trail: next.trail)
    }

    func goUp() {
        guard trail.count > 1 else { return }
        navigate(to: trail[trail.count - 2])
    }

    func jump(toTrailIndex index: Int) {
        guard trail.indices.contains(index) else { return }
        navigate(to: trail[index])
    }

    private func show(_ destination: PaneLocation, trail newTrail: [PaneLocation]) {
        location = destination
        trail = newTrail
        selection = []
        if !filter.isEmpty { filter = "" }
        searchResults = nil
        reload()
    }

    private func trail(for destination: PaneLocation) -> [PaneLocation] {
        switch destination {
        case .local(let url):
            return Self.localTrail(for: url)
        case .driveFolder(let id, _):
            if id == "root" { return [.myDrive] }
            if let existing = trail.firstIndex(where: { $0.driveFolderID == id }) { return Array(trail[...existing]) }
            // Opening a result from search or "Shared with me": its full path isn't known.
            if isSearchingDrive { return [.myDrive, destination] }
            return trail + [destination]
        case .sharedWithMe:
            return [.sharedWithMe]
        }
    }

    static func localTrail(for url: URL) -> [PaneLocation] {
        var urls: [URL] = []
        var current = url.standardizedFileURL
        while true {
            urls.insert(current, at: 0)
            // Stop at "/" by counting components: Foundation gives "/../" as the parent of "/", not "/".
            guard current.pathComponents.count > 1 else { break }
            current = current.deletingLastPathComponent()
        }
        return urls.map { .local($0) }
    }

    // MARK: Opening

    func open(_ ids: Set<BrowserItem.ID>) {
        let chosen = items(with: ids)
        if chosen.count == 1, let folder = chosen[0].folderLocation {
            navigate(to: folder)
            return
        }
        for item in chosen {
            if let url = item.localURL {
                NSWorkspace.shared.open(url)
            } else if let link = item.driveFile?.webViewLink, let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
