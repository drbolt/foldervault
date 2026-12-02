import ServiceManagement
import SwiftUI
import FolderVaultCore

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Account", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("Backups", systemImage: "externaldrive.badge.icloud") { BackupSettings() }
            Tab("Advanced", systemImage: "slider.horizontal.3") { AdvancedSettings() }
        }
        .frame(width: 540)
        .scenePadding(.bottom)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Preferences.notifyOnSuccess) private var notifyOnSuccess = true
    @AppStorage(Preferences.showHiddenFiles) private var showHiddenFiles = false
    @AppStorage(Preferences.foldersOnTop) private var foldersOnTop = true
    @State private var opensAtLogin = LoginItem.isEnabled
    @State private var needsLoginApproval = LoginItem.needsApproval
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Open FolderVault at login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { _, enabled in
                        guard enabled != LoginItem.isEnabled else { return }
                        setLoginItem(enabled)
                    }
                if needsLoginApproval {
                    HStack {
                        Text("Allow FolderVault in System Settings to finish.")
                            .foregroundStyle(.secondary)
                        Button("Open Login Items…") { LoginItem.openSystemSettings() }
                    }
                }
                if let loginItemError {
                    Text(loginItemError).foregroundStyle(.red).font(.callout)
                }
            } footer: {
                Text("Scheduled backups only run while FolderVault is open. It stays in the menu bar when you close its window.")
            }

            Section("Notifications") {
                Toggle("Notify when a backup finishes", isOn: $notifyOnSuccess)
                Text("You're always notified when a backup fails or needs your OK.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Browser") {
                Toggle("Show hidden files on this Mac", isOn: $showHiddenFiles)
                    .onChange(of: showHiddenFiles) { app.browser.local.reload() }
                Toggle("Keep folders on top", isOn: $foldersOnTop)
                    .onChange(of: foldersOnTop) { _, newValue in
                        app.browser.updateFoldersOnTop(newValue)
                    }
            }
        }
        .formStyle(.grouped)
        .onAppear { refreshLoginItemState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginItemState()
        }
    }

    private func refreshLoginItemState() {
        opensAtLogin = LoginItem.isEnabled
        needsLoginApproval = LoginItem.needsApproval
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            try LoginItem.setEnabled(enabled)
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
        }
        refreshLoginItemState()
    }
}

private struct AccountSettings: View {
    @Environment(AppModel.self) private var app
    @State private var confirmingSignOut = false

    var body: some View {
        Form {
            Section("Google Account") {
                switch app.accountState {
                case .signedIn:
                    if let about = app.about {
                        LabeledContent("Signed in as") {
                            HStack(spacing: 8) {
                                AccountAvatar(photoLink: about.user.photoLink, size: 20)
                                Text(about.user.emailAddress ?? about.user.displayName ?? "—")
                            }
                        }
                        if let usage = about.storageQuota.usage ?? about.storageQuota.usageInDrive {
                            LabeledContent("Storage used") {
                                if let limit = about.storageQuota.limit, limit > 0 {
                                    let ratio = min(max(Double(usage) / Double(limit), 0), 1)
                                    VStack(alignment: .trailing, spacing: 4) {
                                        Text("\(Formatting.driveStorage(usage)) of \(Formatting.driveStorage(limit))")
                                            .monospacedDigit()
                                        ProgressView(value: ratio)
                                            .progressViewStyle(.linear)
                                            .tint(ratio >= 0.95 ? .red : (ratio >= 0.85 ? .orange : .accentColor))
                                            .frame(width: 180)
                                        if let driveUsage = about.storageQuota.usageInDrive, driveUsage != usage {
                                            Text("\(Formatting.driveStorage(driveUsage)) in Drive")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                } else {
                                    Text(Formatting.driveStorage(usage))
                                }
                            }
                        }
                    } else {
                        LabeledContent("Status", value: "Signed in")
                    }
                    Button("Sign Out…", role: .destructive) { confirmingSignOut = true }
                case .notConfigured:
                    Text("FolderVault needs a Google OAuth client ID before it can sign in. Put it in Config/Secrets.xcconfig and build the app again. The README walks through creating one.")
                        .foregroundStyle(.secondary)
                case .checking, .signingIn:
                    ProgressView()
                case .needsSignInAgain:
                    Text("Google asked FolderVault to sign in again.")
                        .foregroundStyle(.secondary)
                    SignInButton(title: "Sign In Again…")
                case .signedOut:
                    SignInButton()
                }
            }

            Section {
                LabeledContent("Access", value: "All files in your Google Drive")
            } footer: {
                Text("FolderVault asks for full Drive access so the browser can show and reorganize everything. Your sign-in is kept in your login keychain. You can remove access anytime at myaccount.google.com/connections.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Sign out of Google Drive?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await app.signOut() } }
        } message: {
            Text("Scheduled backups stop until you sign in again. Nothing is deleted.")
        }
    }
}

private struct BackupSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Preferences.pauseSchedules) private var pauseSchedules = false
    @AppStorage(Preferences.extraExclusions) private var extraExclusions = ""
    @AppStorage(Preferences.safetyPercent) private var safetyPercent = 20
    @AppStorage(Preferences.safetyCount) private var safetyCount = 500

    var body: some View {
        Form {
            Section {
                Toggle("Pause all scheduled backups", isOn: $pauseSchedules)
                    .onChange(of: pauseSchedules) { app.scheduler.reschedule() }
            } footer: {
                Text("Back Up Now still works while paused.")
            }

            Section {
                TextField("Patterns", text: $extraExclusions, prompt: Text("node_modules\n.cache\n*.tmp"), axis: .vertical)
                    .lineLimit(3...8)
                    .labelsHidden()
                    .font(.body.monospaced())
            } header: {
                Text("Always Skip")
            } footer: {
                Text("Applied to every backup. One name or pattern per line; * is a wildcard. A pattern with a slash, like Projects/*/build, matches a path inside the backed-up folder.")
            }

            Section {
                Stepper("Ask when more than \(safetyPercent)% of files would go", value: $safetyPercent, in: 5...100, step: 5)
                Stepper("…or \(safetyCount) or more files at once", value: $safetyCount, in: 50...10_000, step: 50)
            } header: {
                Text("Deletion Safety")
            } footer: {
                Text("When files disappear from your Mac, their copies go to the trash in Google Drive. If a backup would trash a lot at once, FolderVault stops and asks first, in case a disk is missing or something went wrong.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct AdvancedSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Preferences.parallelTransfers) private var parallelTransfers = 4

    var body: some View {
        Form {
            Section {
                Stepper("Upload up to \(parallelTransfers) files at once", value: $parallelTransfers, in: 1...8)
            } footer: {
                Text("More is faster on a quick connection. Fewer leaves more bandwidth for everything else.")
            }

            Section("App Data") {
                LabeledContent("Location", value: Formatting.abbreviatedPath(AppPaths.support.path))
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.support]) }
            }
        }
        .formStyle(.grouped)
    }
}
