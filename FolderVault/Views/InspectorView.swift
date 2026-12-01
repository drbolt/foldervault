import SwiftData
import SwiftUI
import FolderVaultCore

/// The right-hand panel: details about the selection, and every transfer and backup in progress.
struct InspectorView: View {
    @Environment(AppModel.self) private var app

    private var sortedRunningJobIDs: [UUID] {
        app.backups.progress.keys.sorted { lhs, rhs in
            let leftName = app.backupName(lhs)
            let rightName = app.backupName(rhs)
            if leftName != rightName {
                return leftName.localizedStandardCompare(rightName) == .orderedAscending
            }
            return lhs.uuidString < rhs.uuidString
        }
    }

    var body: some View {
        Form {
            Section("Selection") {
                if app.isBrowsing {
                    let selected = app.browser.active.selectedItems
                    if selected.count == 1 {
                        ItemDetails(item: selected[0])
                    } else if selected.count > 1 {
                        MultiItemDetails(items: selected, side: app.browser.activeSide)
                    } else {
                        Text("Select a file or folder to see its details.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Switch to Browse to inspect files and folders.")
                        .foregroundStyle(.secondary)
                }
            }

            if app.backups.isAnyRunning {
                Section("Backups") {
                    ForEach(sortedRunningJobIDs, id: \.self) { jobID in
                        if let progress = app.backups.progress[jobID] {
                            RunningBackupRow(jobID: jobID, progress: progress)
                        }
                    }
                }
            }

            Section {
                if app.transfers.transfers.isEmpty {
                    Text("Drag items between the two panes to copy them.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(app.transfers.transfers.reversed()) { transfer in
                        TransferRow(transfer: transfer)
                    }
                }
            } header: {
                HStack {
                    Text("Transfers")
                    Spacer()
                    if app.transfers.hasFinished {
                        Button("Clear") { app.transfers.clearFinished() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ItemDetails: View {
    @Environment(AppModel.self) private var app
    let item: BrowserItem

    var body: some View {
        VStack(spacing: 8) {
            FileIcon(item: item)
                .frame(width: 64, height: 64)
            Text(item.name)
                .font(.headline)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)

        LabeledContent("Kind", value: item.kind)
        if let size = item.size {
            LabeledContent("Size", value: Formatting.bytes(size))
        }
        if let modified = item.modified {
            LabeledContent("Modified", value: Formatting.date(modified))
        }
        if let url = item.localURL {
            LabeledContent("Where", value: Formatting.abbreviatedPath(url.deletingLastPathComponent().path))
            Button("Show in Finder") { app.browser.revealInFinder([item]) }
        } else if let file = item.driveFile {
            LabeledContent("Where", value: "Google Drive")
            if file.isGoogleWorkspaceFile {
                LabeledContent("Downloads as", value: file.exportFormat.map { ".\($0.fileExtension)" } ?? "Can't be downloaded")
            }
            if file.ownedByMe == false {
                LabeledContent("Owner", value: "Shared with you")
            }
            if file.webViewLink != nil {
                Button("Open in Google Drive") { app.browser.openInBrowser([item]) }
            }
        }
    }
}

private struct MultiItemDetails: View {
    @Environment(AppModel.self) private var app
    let items: [BrowserItem]
    let side: PaneSide

    private var folderCount: Int { items.count(where: \.isFolder) }
    private var fileCount: Int { items.count - folderCount }
    private var knownTotalSize: Int64 { items.compactMap(\.size).reduce(0, +) }
    private var hasKnownSizes: Bool { items.contains { $0.size != nil } }

    private var canCopyToOtherPane: Bool {
        guard app.isSignedIn, app.browser.otherPaneDestinationName(for: side) != nil else { return false }
        if side == .drive {
            return items.contains { $0.driveFile?.isDownloadable == true }
        }
        return true
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .frame(height: 52)
            Text("\(items.count) items selected")
                .font(.headline)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)

        LabeledContent("Summary", value: breakdown)
        if hasKnownSizes {
            LabeledContent("Total size", value: Formatting.bytes(knownTotalSize))
        }
        LabeledContent("Where", value: side == .local ? "This Mac" : "Google Drive")

        if let destination = app.browser.otherPaneDestinationName(for: side), canCopyToOtherPane {
            Button(side == .local ? "Upload to “\(destination)”" : "Download to “\(destination)”") {
                app.browser.copyToOtherPane(items, from: side)
            }
        }
        if side == .local {
            Button("Show in Finder") { app.browser.revealInFinder(items) }
        }
        Button("Move to Trash", role: .destructive) { app.browser.trash(items) }
    }

    private var breakdown: String {
        var parts: [String] = []
        if folderCount > 0 { parts.append("\(folderCount) \(folderCount == 1 ? "folder" : "folders")") }
        if fileCount > 0 { parts.append("\(fileCount) \(fileCount == 1 ? "file" : "files")") }
        return parts.joined(separator: ", ")
    }
}

private struct RunningBackupRow: View {
    @Environment(AppModel.self) private var app
    let jobID: UUID
    let progress: BackupProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(app.backupName(jobID))
                    .lineLimit(1)
                Spacer()
                Button("Stop", systemImage: "stop.circle") { app.backups.cancel(jobID) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Stop this backup")
            }
            if let fraction = progress.fractionCompleted {
                ProgressView(value: fraction)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
            Text(progress.detailText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

struct TransferRow: View {
    @Environment(AppModel.self) private var app
    let transfer: TransferQueue.Transfer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: transfer.direction == .upload ? "icloud.and.arrow.up" : "icloud.and.arrow.down")
                    .foregroundStyle(.secondary)
                Text(transfer.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                stateAccessory
            }
            if transfer.state == .running {
                if let fraction = transfer.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            Text("To “\(transfer.destinationName)” · \(transfer.statusText)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .monospacedDigit()
        }
    }

    @ViewBuilder private var stateAccessory: some View {
        switch transfer.state {
        case .waiting, .running:
            Button("Stop", systemImage: "xmark.circle.fill") { app.transfers.cancel(transfer) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Stop")
        case .finished:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

extension BackupProgress {
    var detailText: String {
        switch phase {
        case .uploading where totalBytes > 0:
            "\(Formatting.bytes(bytesUploaded)) of \(Formatting.bytes(totalBytes)) · \(completedItems) of \(totalItems) items"
        case .uploading, .creatingFolders, .trashing:
            totalItems > 0 ? "\(phase.rawValue) · \(completedItems) of \(totalItems)" : phase.rawValue
        default:
            phase.rawValue + "…"
        }
    }
}

extension AppModel {
    func backupName(_ jobID: UUID) -> String {
        let jobs = try? container.mainContext.fetch(FetchDescriptor<BackupJob>(predicate: #Predicate { $0.id == jobID }))
        return jobs?.first?.name ?? "Backup"
    }
}
