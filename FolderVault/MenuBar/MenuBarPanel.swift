import AppKit
import Observation
import SwiftData
import SwiftUI

/// Owns the macOS menu bar icon (`NSStatusItem`) and its non-activating popover (`NSPopover`).
/// Unlike SwiftUI's `MenuBarExtra(.window)`, showing an `NSPopover` from a status item does not
/// activate the application, so clicking the menu bar icon never pulls the main window forward.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let app: AppModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var currentSymbol: String?

    init(app: AppModel) {
        self.app = app
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        popover = NSPopover()
        super.init()

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let hosting = NSHostingController(
            rootView: MenuBarPanel()
                .environment(app)
                .modelContainer(app.container)
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        app.closeMenuBarPopover = { [weak self] in self?.closePopover() }
        updateIcon()
        observeIconState()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        startDismissMonitors()
    }

    func closePopover() {
        guard popover.isShown else { return }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        stopDismissMonitors()
    }

    private func startDismissMonitors() {
        stopDismissMonitors()
        // When the app isn't active, AppKit's `.transient` behavior alone may not catch clicks in other apps.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                self?.closePopover()
                return nil
            }
            return event
        }
    }

    private func stopDismissMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func observeIconState() {
        withObservationTracking {
            _ = app.backups.isAnyRunning
            _ = app.transfers.active
            _ = app.backups.pendingApproval
            _ = app.menuBarNeedsAttention
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateIcon()
                self.observeIconState()
            }
        }
    }

    private var symbolName: String {
        if app.backups.isAnyRunning || !app.transfers.active.isEmpty { return "arrow.triangle.2.circlepath.icloud.fill" }
        if app.backups.pendingApproval != nil || app.menuBarNeedsAttention { return "exclamationmark.icloud.fill" }
        return "icloud.fill"
    }

    private func updateIcon() {
        let symbol = symbolName
        guard symbol != currentSymbol else { return }
        currentSymbol = symbol
        statusItem.button?.image = Self.icon(symbol)
    }

    /// The menu bar draws symbols at the menu bar font size. Ours is drawn 10% larger.
    private static func icon(_ name: String) -> NSImage {
        let pointSize = NSFont.menuBarFont(ofSize: 0).pointSize * 1.1
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "FolderVault")?
            .withSymbolConfiguration(configuration) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// The panel that opens from the menu bar icon.
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var app
    @Query(sort: \BackupJob.createdAt) private var jobs: [BackupJob]
    @AppStorage(Preferences.pauseSchedules) private var pauseSchedules = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            panelContent(now: context.date)
        }
    }

    private func panelContent(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("FolderVault")
                    .font(.headline)
                Spacer()
                Text(statusText(now: now))
                    .font(.caption)
                    .foregroundStyle(statusColor)
            }

            if let approval = app.backups.pendingApproval {
                VStack(alignment: .leading, spacing: 8) {
                    Label("“\(approval.jobName)” wants to trash \(approval.removing) files in Google Drive", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    HStack {
                        Button("Skip This Time") { app.backups.resolve(approval, approve: false) }
                        Button("Move to Trash", role: .destructive) { app.backups.resolve(approval, approve: true) }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: .rect(cornerRadius: 10))
            }

            if jobs.isEmpty {
                Text("No backups yet. Open FolderVault to add a folder.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if jobs.count > 5 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(jobs) { MenuBarJobRow(job: $0, now: now) }
                    }
                    .padding(.trailing, 4)
                }
                .frame(height: 260)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(jobs) { MenuBarJobRow(job: $0, now: now) }
                }
            }

            if !app.transfers.active.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Transfers")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(app.transfers.active.count) active")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(app.transfers.active.prefix(3)) { transfer in
                        MenuBarTransferRow(transfer: transfer)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Button("Back Up All Now", systemImage: "arrow.clockwise.icloud") { app.backups.runAll() }
                    .disabled(jobs.isEmpty || !app.isSignedIn)
                Button(
                    pauseSchedules ? "Resume Scheduled Backups" : "Pause Scheduled Backups",
                    systemImage: pauseSchedules ? "play.circle" : "pause.circle"
                ) {
                    pauseSchedules.toggle()
                    app.scheduler.reschedule()
                }
                Button("Open FolderVault", systemImage: "macwindow") { app.showMainWindow() }
                Button("Settings…", systemImage: "gearshape") { app.showSettingsWindow() }
            }
            .buttonStyle(.borderless)

            Divider()

            // No ⌘Q here: in FolderVault, ⌘Q means "close to the menu bar", not "stop backing up".
            Button("Quit FolderVault") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
                .help("Quits completely. Scheduled backups don't run until you open FolderVault again.")
        }
        .padding(14)
        .frame(width: 320)
    }

    private var statusColor: Color {
        if app.backups.pendingApproval != nil || jobs.contains(where: \.needsAttention) || app.accountState == .needsSignInAgain {
            return .orange
        }
        return .secondary
    }

    private func statusText(now: Date) -> String {
        let _ = now
        switch app.accountState {
        case .signedIn:
            if app.backups.pendingApproval != nil { return "Approval needed" }
            if app.backups.isAnyRunning { return "Backing up…" }
            if !app.transfers.active.isEmpty { return "Transferring…" }
            if jobs.contains(where: \.needsAttention) { return "Needs attention" }
            if pauseSchedules { return "Schedules paused" }
            if jobs.isEmpty { return "No backups" }
            if let last = jobs.compactMap(\.lastSuccessAt).max() { return "Last backup \(Formatting.relative(last))" }
            return "Ready"
        case .needsSignInAgain: return "Sign in again"
        case .notConfigured: return "Setup needed"
        default: return "Not signed in"
        }
    }
}

private struct MenuBarTransferRow: View {
    @Environment(AppModel.self) private var app
    let transfer: TransferQueue.Transfer

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: transfer.direction == .upload ? "icloud.and.arrow.up" : "icloud.and.arrow.down")
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(transfer.statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            Spacer()
            Button("Stop", systemImage: "xmark.circle.fill") { app.transfers.cancel(transfer) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
    }
}

private struct MenuBarJobRow: View {
    @Environment(AppModel.self) private var app
    let job: BackupJob
    let now: Date

    var body: some View {
        HStack(spacing: 10) {
            Button {
                app.selection = .backup(job.id)
                app.showMainWindow()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .foregroundStyle(color)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.name)
                            .lineLimit(1)
                        if let progress = app.backups.progress[job.id] {
                            if let fraction = progress.fractionCompleted {
                                ProgressView(value: fraction).controlSize(.small)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                                    .controlSize(.small)
                            }
                            Text(progress.detailText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if app.backups.isRunning(job.id) {
                Button("Stop", systemImage: "stop.circle") { app.backups.cancel(job.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            } else {
                Button("Back Up Now", systemImage: "arrow.clockwise") { app.backups.run(job) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(!app.isSignedIn)
            }
        }
    }

    private var symbol: String {
        if app.backups.isRunning(job.id) { return "arrow.triangle.2.circlepath" }
        if job.needsAttention { return "exclamationmark.triangle.fill" }
        if job.lastSuccessAt != nil { return "checkmark.circle.fill" }
        return "circle.dashed"
    }

    private var color: Color {
        if app.backups.isRunning(job.id) { return .accentColor }
        if job.needsAttention { return .orange }
        if job.lastSuccessAt != nil { return .green }
        return .secondary
    }

    private var detail: String {
        let _ = now
        if job.needsAttention, let status = job.lastStatus { return status }
        if let success = job.lastSuccessAt { return "Backed up \(Formatting.relative(success))" }
        return "Not backed up yet"
    }
}
