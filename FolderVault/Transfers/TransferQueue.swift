import Foundation
import Observation
import FolderVaultCore

/// Uploads and downloads started from the browser, run a few at a time.
@MainActor @Observable
final class TransferQueue {
    enum Direction { case upload, download }

    enum Destination: Hashable {
        case drive(folderID: String)
        case local(URL)
    }

    enum State: Equatable {
        case waiting, running, finished, failed(String), cancelled
    }

    @MainActor @Observable
    final class Transfer: Identifiable {
        let id = UUID()
        let direction: Direction
        let name: String
        let destinationName: String
        let destination: Destination
        fileprivate let work: Work
        var state: State = .waiting
        var totalBytes: Int64 = 0
        var completedBytes: Int64 = 0
        var hasUnknownSizes = false
        var totalFiles = 0
        var completedFiles = 0
        var skippedFiles = 0
        @ObservationIgnored fileprivate var task: Task<Void, Never>?

        fileprivate init(direction: Direction, name: String, destinationName: String, destination: Destination, work: Work) {
            self.direction = direction
            self.name = name
            self.destinationName = destinationName
            self.destination = destination
            self.work = work
        }

        var isActive: Bool { state == .waiting || state == .running }

        var fraction: Double? {
            if state == .finished { return 1 }
            if hasUnknownSizes {
                return totalFiles > 1 ? min(Double(completedFiles) / Double(totalFiles), 1) : nil
            }
            guard totalBytes > 0 else { return nil }
            return min(Double(completedBytes) / Double(totalBytes), 1)
        }

        var statusText: String {
            switch state {
            case .waiting: return "Waiting…"
            case .running:
                let bytes: String
                if totalBytes > 0, !hasUnknownSizes {
                    bytes = "\(Formatting.bytes(min(completedBytes, totalBytes))) of \(Formatting.bytes(totalBytes))"
                } else if completedBytes > 0 {
                    bytes = "\(Formatting.bytes(completedBytes)) \(direction == .upload ? "uploaded" : "downloaded")"
                } else {
                    bytes = "Preparing…"
                }
                return totalFiles > 1 ? "\(bytes) · \(completedFiles) of \(totalFiles) files" : bytes
            case .finished:
                return skippedFiles > 0 ? "Done · \(skippedFiles) Google files skipped" : "Done"
            case .failed(let message): return message
            case .cancelled: return "Stopped"
            }
        }
    }

    fileprivate enum Work {
        case upload(URL, folderID: String)
        case download(DriveFile, folder: URL)
    }

    private(set) var transfers: [Transfer] = []
    @ObservationIgnored var onFinished: ((Transfer) -> Void)?
    @ObservationIgnored var onError: ((any Error) -> Void)?
    @ObservationIgnored private let drive: DriveClient?

    init(drive: DriveClient?) {
        self.drive = drive
    }

    var active: [Transfer] { transfers.filter(\.isActive) }
    var hasFinished: Bool { transfers.contains { !$0.isActive } }

    func upload(_ urls: [URL], toFolderID folderID: String, folderName: String) {
        for url in urls {
            transfers.append(Transfer(
                direction: .upload, name: url.lastPathComponent, destinationName: folderName,
                destination: .drive(folderID: folderID), work: .upload(url, folderID: folderID)
            ))
        }
        pump()
    }

    func download(_ files: [DriveFile], to folder: URL) {
        for file in files where file.isDownloadable {
            transfers.append(Transfer(
                direction: .download, name: file.localFileName,
                destinationName: FileManager.default.displayName(atPath: folder.path),
                destination: .local(folder), work: .download(file, folder: folder)
            ))
        }
        pump()
    }

    func cancel(_ transfer: Transfer) {
        if transfer.state == .waiting { transfer.state = .cancelled }
        transfer.task?.cancel()
    }

    func cancelAll() {
        for transfer in active { cancel(transfer) }
    }

    func clearFinished() {
        transfers.removeAll { !$0.isActive }
    }

    private func pump() {
        let running = transfers.count { $0.state == .running }
        var available = Preferences.parallel - running
        for transfer in transfers where transfer.state == .waiting && available > 0 {
            start(transfer)
            available -= 1
        }
    }

    private func start(_ transfer: Transfer) {
        guard let drive else {
            transfer.state = .failed("Sign in to Google Drive first.")
            return
        }
        transfer.state = .running
        transfer.task = Task { [weak self] in
            do {
                switch transfer.work {
                case .upload(let url, let folderID):
                    try await Self.upload(url, to: folderID, drive: drive, transfer: transfer)
                case .download(let file, let folder):
                    try await Self.download(file, to: folder, drive: drive, transfer: transfer)
                }
                transfer.state = .finished
            } catch is CancellationError {
                transfer.state = .cancelled
            } catch let error as URLError where error.code == .cancelled {
                transfer.state = .cancelled
            } catch {
                transfer.state = .failed(error.localizedDescription)
                self?.onError?(error)
            }
            self?.onFinished?(transfer)
            self?.pump()
        }
    }

    /// Sets the byte count from a progress callback without going backwards.
    private static func progressHandler(_ transfer: Transfer, base: Int64) -> ByteProgress {
        { [weak transfer] sent in
            Task { @MainActor in
                guard let transfer else { return }
                transfer.completedBytes = max(transfer.completedBytes, base + sent)
            }
        }
    }

    // MARK: Uploading

    private static func upload(_ url: URL, to folderID: String, drive: DriveClient, transfer: Transfer) async throws {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isFolder else {
            let size = (try? DriveClient.fileSize(of: url)) ?? 0
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            transfer.totalBytes = size
            transfer.totalFiles = 1
            _ = try await drive.upload(
                fileAt: url, name: url.lastPathComponent, parentID: folderID, replacing: nil,
                modifiedTime: modified, appProperties: [:], progress: progressHandler(transfer, base: 0)
            )
            transfer.completedBytes = size
            transfer.completedFiles = 1
            return
        }

        let snapshot = await scan(url)
        transfer.totalBytes = snapshot.totalBytes
        transfer.totalFiles = snapshot.files.count

        var folderIDs = ["": try await drive.createFolder(name: url.lastPathComponent, parentID: folderID).id]
        for path in snapshot.folders.filter({ !$0.isEmpty }).sorted(by: { BackupPath.depth(of: $0) < BackupPath.depth(of: $1) }) {
            try Task.checkCancellation()
            guard let parent = folderIDs[BackupPath.parent(of: path)] else { continue }
            folderIDs[path] = try await drive.createFolder(name: BackupPath.name(of: path), parentID: parent).id
        }
        for (path, info) in snapshot.files.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard let parent = folderIDs[BackupPath.parent(of: path)] else { continue }
            let base = transfer.completedBytes
            _ = try await drive.upload(
                fileAt: url.appending(path: path), name: BackupPath.name(of: path), parentID: parent, replacing: nil,
                modifiedTime: info.modified, appProperties: [:], progress: progressHandler(transfer, base: base)
            )
            transfer.completedBytes = base + info.size
            transfer.completedFiles += 1
        }
    }

    nonisolated private static func scan(_ url: URL) async -> LocalSnapshot {
        LocalScanner.scan(root: url, rules: .withSystemPatterns([]))
    }

    // MARK: Downloading

    private static func download(_ file: DriveFile, to folder: URL, drive: DriveClient, transfer: Transfer) async throws {
        guard let folderID = file.browsableFolderID else {
            let destination = LocalFileSystem.uniqueURL(named: file.localFileName, in: folder)
            transfer.totalBytes = file.size ?? 0
            transfer.hasUnknownSizes = file.size == nil
            transfer.totalFiles = 1
            try await drive.download(file, to: destination, progress: progressHandler(transfer, base: 0))
            setModificationDate(file.modifiedTime, of: destination)
            if transfer.totalBytes > 0 { transfer.completedBytes = transfer.totalBytes }
            transfer.completedFiles = 1
            return
        }

        // Collect the whole folder first so progress has a total. Guard against shortcut cycles.
        var files: [(path: String, file: DriveFile)] = []
        var folders: [String] = []
        var visited: Set<String> = [folderID]
        var queue = [(path: "", id: folderID)]
        while let next = queue.popLast() {
            try Task.checkCancellation()
            for child in try await drive.children(ofFolder: next.id) {
                if let childFolderID = child.browsableFolderID {
                    guard visited.insert(childFolderID).inserted else { continue }
                    let path = BackupPath.join(next.path, child.safeLocalName)
                    folders.append(path)
                    queue.append((path, childFolderID))
                } else if child.isDownloadable {
                    let path = BackupPath.join(next.path, child.localFileName)
                    files.append((path, child))
                } else {
                    transfer.skippedFiles += 1
                }
            }
        }
        transfer.totalBytes = files.reduce(0) { $0 + ($1.file.size ?? 0) }
        transfer.hasUnknownSizes = files.contains { $0.file.size == nil }
        transfer.totalFiles = files.count

        let root = LocalFileSystem.uniqueURL(named: file.safeLocalName, in: folder)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for path in folders {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        for entry in files {
            try Task.checkCancellation()
            let parent = root.appending(path: BackupPath.parent(of: entry.path))
            let destination = LocalFileSystem.uniqueURL(named: BackupPath.name(of: entry.path), in: parent)
            let base = transfer.completedBytes
            try await drive.download(entry.file, to: destination, progress: progressHandler(transfer, base: base))
            setModificationDate(entry.file.modifiedTime, of: destination)
            if let size = entry.file.size {
                transfer.completedBytes = max(transfer.completedBytes, base + size)
            }
            transfer.completedFiles += 1
        }
    }

    private static func setModificationDate(_ date: Date?, of url: URL) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}
