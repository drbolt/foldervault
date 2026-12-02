import SwiftData
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Query(sort: \BackupJob.createdAt) private var jobs: [BackupJob]

    var body: some View {
        @Bindable var app = app

        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            detail
        }
        .inspector(isPresented: $app.showInspector) {
            // The toolbar's search field (about 320 points wide) sits above the inspector when
            // it's open. A narrower inspector left the field hanging over the browser.
            InspectorView()
                .inspectorColumnWidth(min: 340, ideal: 340, max: 460)
        }
        .toolbar { toolbar }
        .sheet(isPresented: $app.isAddingBackup) {
            AddBackupSheet(initialFolder: app.addBackupFolder)
        }
        .confirmationDialog(
            "Move files to the trash in Google Drive?",
            item: approvalBinding,
            titleVisibility: .visible
        ) { approval in
            Button("Move \(approval.removing) Files to Trash", role: .destructive) {
                app.backups.resolve(approval, approve: true)
            }
            Button("Skip This Time", role: .cancel) {
                app.backups.resolve(approval, approve: false)
            }
        } message: { approval in
            Text("\(approval.removing) of the \(approval.total) files in “\(approval.jobName)” are no longer on this Mac. If you continue, their copies move to the trash in Google Drive, where they can be restored for 30 days.")
        }
        .alert(app.alert?.title ?? "", isPresented: alertBinding, presenting: app.alert) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .frame(minWidth: 960, minHeight: 560)
        .onAppear {
            app.openMainWindow = { openWindow(id: "main") }
            app.openSettingsWindow = { openSettings() }
        }
    }

    @ViewBuilder private var detail: some View {
        switch app.selection {
        case .browse, nil:
            BrowserView()
        case .history:
            HistoryView()
        case .backup(let id):
            BackupDetailView(jobID: id)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if app.isBrowsing {
            let pane = app.browser.active
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") { pane.goBack() }
                    .disabled(!pane.canGoBack)
                    .help("Back")
                Button("Forward", systemImage: "chevron.right") { pane.goForward() }
                    .disabled(!pane.canGoForward)
                    .help("Forward")
            }

            ToolbarItemGroup {
                Button("New Folder", systemImage: "folder.badge.plus") { app.browser.beginNewFolder() }
                    .disabled(!pane.location.acceptsDrops || (pane.side == .drive && !app.isSignedIn))
                    .help("New Folder")
                Button("Move to Trash", systemImage: "trash") { app.browser.trash(pane.selectedItems) }
                    .disabled(pane.selection.isEmpty)
                    .help("Move to Trash")
            }
            .visibilityPriority(.low)

            ToolbarSpacer(.fixed)
        }

        ToolbarItem {
            Button("Inspector", systemImage: "sidebar.trailing") { app.showInspector.toggle() }
                .help(app.showInspector ? "Hide Inspector" : "Show Inspector")
        }
        .visibilityPriority(.low)

        ToolbarSpacer(.fixed)

        ToolbarItem(placement: .primaryAction) {
            BackUpNowButton(jobs: jobs)
        }
        .visibilityPriority(.high)
    }

    /// Closing the dialog without choosing (Esc) counts as "Skip This Time".
    private var approvalBinding: Binding<BackupCoordinator.Approval?> {
        Binding(
            get: { app.backups.pendingApproval },
            set: { if $0 == nil { app.backups.dismissPendingApproval() } }
        )
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { app.alert != nil }, set: { if !$0 { app.alert = nil } })
    }
}

/// The one prominent action in the toolbar.
private struct BackUpNowButton: View {
    @Environment(AppModel.self) private var app
    let jobs: [BackupJob]

    private var selectedJobID: UUID? {
        if case .backup(let id) = app.selection { return id }
        return nil
    }

    private var allRunning: Bool {
        !jobs.isEmpty && jobs.allSatisfy { app.backups.isRunning($0.id) }
    }

    var body: some View {
        if let id = selectedJobID, app.backups.isRunning(id) {
            Button("Stop Backup", systemImage: "stop.fill") { app.backups.cancel(id) }
                .labelStyle(.titleAndIcon)
                .help("Stop this backup. What's already uploaded is kept.")
        } else if selectedJobID == nil, allRunning {
            Button("Stop Backups", systemImage: "stop.fill") { app.backups.cancelAll() }
                .labelStyle(.titleAndIcon)
                .help("Stop all running backups. What's already uploaded is kept.")
        } else {
            Button("Back Up Now", systemImage: "arrow.clockwise.icloud") { app.backUpNow() }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.glassProminent)
                .disabled(jobs.isEmpty || !app.isSignedIn)
                .help(selectedJobID == nil ? "Back up every folder now" : "Back up this folder now")
        }
    }
}
