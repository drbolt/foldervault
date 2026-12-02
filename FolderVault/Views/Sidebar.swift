import AuthenticationServices
import SwiftData
import SwiftUI
import FolderVaultCore

struct Sidebar: View {
    @Environment(AppModel.self) private var app
    @Query(sort: \BackupJob.createdAt) private var jobs: [BackupJob]
    @AppStorage(Preferences.pauseSchedules) private var pauseSchedules = false
    @State private var jobToDelete: BackupJob?

    var body: some View {
        @Bindable var app = app

        List(selection: $app.selection) {
            Section("Library") {
                Label("Browse", systemImage: "rectangle.split.2x1")
                    .tag(SidebarItem.browse)
                Label("History", systemImage: "clock.arrow.circlepath")
                    .tag(SidebarItem.history)
            }

            Section {
                ForEach(jobs) { job in
                    BackupSidebarRow(job: job)
                        .tag(SidebarItem.backup(job.id))
                        .contextMenu {
                            Button("Back Up Now") { app.backups.run(job) }
                                .disabled(!app.isSignedIn || app.backups.isRunning(job.id))
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: job.sourcePath)])
                            }
                            Divider()
                            Button("Delete Backup…", role: .destructive) {
                                jobToDelete = job
                            }
                        }
                }
                if jobs.isEmpty {
                    Text("Add a folder to start backing it up.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Backups")
                    Spacer()
                    if pauseSchedules, !jobs.isEmpty {
                        Text("Paused")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button("Add Backup…", systemImage: "plus") { app.beginAddBackup() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(app.configuration == nil)
                        .help("Add Backup…")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                SidebarFooter()
            }
        }
        .confirmationDialog(
            jobToDelete.map { "Delete “\($0.name)”?" } ?? "Delete Backup?",
            isPresented: Binding(get: { jobToDelete != nil }, set: { if !$0 { jobToDelete = nil } }),
            titleVisibility: .visible,
            presenting: jobToDelete
        ) { job in
            Button("Delete Backup", role: .destructive) {
                app.deleteBackup(job)
                jobToDelete = nil
            }
        } message: { _ in
            Text("FolderVault stops backing up this folder. Nothing is deleted from your Mac or from Google Drive.")
        }
    }
}

private struct BackupSidebarRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let job: BackupJob

    var body: some View {
        HStack(spacing: 6) {
            Label {
                Text(job.name)
                    .lineLimit(1)
            } icon: {
                Image(systemName: "folder")
            }
            Spacer(minLength: 4)
            if app.backups.isRunning(job.id) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.tint)
                    .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
            } else if job.needsAttention {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct SidebarFooter: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ActivityPill()
            AccountSummary()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Circular Google account avatar with SF Symbol fallback.
struct AccountAvatar: View {
    let photoLink: String?
    var size: CGFloat = 16

    var body: some View {
        if let photoLink, let url = URL(string: photoLink) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(.secondary)
        }
    }
}

/// Your Google account and how much Drive storage is used.
struct AccountSummary: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        switch app.accountState {
        case .signedIn:
            if let about = app.about {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        AccountAvatar(photoLink: about.user.photoLink, size: 16)
                        Text(about.user.emailAddress ?? about.user.displayName ?? "Google Drive")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let used = about.storageQuota.usage ?? about.storageQuota.usageInDrive {
                        if let limit = about.storageQuota.limit, limit > 0 {
                            let ratio = min(max(Double(used) / Double(limit), 0), 1)
                            ProgressView(value: ratio)
                                .progressViewStyle(.linear)
                                .controlSize(.mini)
                                .tint(quotaTint(for: ratio))
                            Text("\(Formatting.driveStorage(used)) of \(Formatting.driveStorage(limit)) used")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("\(Formatting.driveStorage(used)) used")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                .help(storageHelp(for: about.storageQuota))
            } else {
                Label("Google Drive", systemImage: "person.crop.circle.fill")
                    .font(.caption)
            }
        case .notConfigured:
            Label("Google client ID needed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .needsSignInAgain:
            SignInButton(title: "Sign In Again…")
                .controlSize(.small)
        case .checking, .signingIn:
            ProgressView().controlSize(.small)
        case .signedOut:
            SignInButton(title: "Sign In to Google…")
                .controlSize(.small)
        }
    }

    private func quotaTint(for ratio: Double) -> Color {
        if ratio >= 0.95 { return .red }
        if ratio >= 0.85 { return .orange }
        return .accentColor
    }

    private func storageHelp(for quota: DriveAbout.StorageQuota) -> String {
        var parts: [String] = []
        if let usage = quota.usage, let limit = quota.limit, limit > 0 {
            let pct = Int(((Double(usage) / Double(limit)) * 100).rounded())
            parts.append("Google account storage: \(Formatting.driveStorage(usage)) of \(Formatting.driveStorage(limit)) (\(pct)%)")
        } else if let usage = quota.usage {
            parts.append("Google account storage: \(Formatting.driveStorage(usage)) used")
        }
        if let driveUsage = quota.usageInDrive {
            parts.append("Google Drive: \(Formatting.driveStorage(driveUsage))")
        }
        if let trashUsage = quota.usageInDriveTrash, trashUsage > 0 {
            parts.append("Drive Trash: \(Formatting.driveStorage(trashUsage))")
        }
        return parts.joined(separator: "\n")
    }
}

struct SignInButton: View {
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    var title: String = "Sign In to Google…"

    var body: some View {
        Button(title, systemImage: "person.crop.circle.badge.plus") {
            Task { await app.signIn(using: webAuthenticationSession) }
        }
        .disabled(app.accountState == .signingIn || app.configuration == nil)
    }
}

/// Shown in place of the Drive pane until you sign in.
struct DriveSignInView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        switch app.accountState {
        case .notConfigured:
            ContentUnavailableView {
                Label("Add a Google Client ID", systemImage: "key")
            } description: {
                Text("Create an iOS OAuth client in Google Cloud Console, then put its ID in Config/Secrets.xcconfig and build again. The README has step-by-step instructions.")
            }
        case .checking, .signingIn:
            ProgressView("Connecting to Google Drive…")
        default:
            ContentUnavailableView {
                Label(app.accountState == .needsSignInAgain ? "Sign In Again" : "Connect Google Drive", systemImage: "externaldrive.badge.icloud")
            } description: {
                Text(app.accountState == .needsSignInAgain
                     ? "Google asked FolderVault to sign in again before it can reach your Drive."
                     : "Sign in to browse your Drive and back up folders to it. Because this app is just for you, Google shows a warning that it hasn't verified it. Choose Advanced, then Continue.")
            } actions: {
                SignInButton()
                    .buttonStyle(.glassProminent)
            }
        }
    }
}
