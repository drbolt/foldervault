import SwiftData
import SwiftUI

@main
struct FolderVaultApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var app = AppModel()

    var body: some Scene {
        Window("FolderVault", id: "main") {
            MainWindow()
                .environment(app)
        }
        .modelContainer(app.container)
        .defaultSize(width: 1240, height: 760)
        .commands { AppCommands(app: app) }

        MenuBarExtra {
            MenuBarPanel()
                .environment(app)
                .modelContainer(app.container)
        } label: {
            // The label reads the backups too (to show the "needs attention" icon), so it needs the database.
            MenuBarLabel()
                .environment(app)
                .modelContainer(app.container)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(app)
                .modelContainer(app.container)
        }
    }
}

struct AppCommands: Commands {
    let app: AppModel

    var body: some Commands {
        // ⌘Q closes FolderVault but keeps it in the menu bar, so scheduled backups keep running.
        // Quitting completely (⌥⌘Q, or Quit in the menu bar panel) stops them.
        CommandGroup(replacing: .appTermination) {
            Button("Close FolderVault") { app.moveToMenuBar() }
                .keyboardShortcut("q")
            Button("Quit FolderVault") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: [.command, .option])
        }

        CommandGroup(replacing: .newItem) {
            Button("New Backup…") {
                app.showMainWindow()
                app.beginAddBackup()
            }
            .keyboardShortcut("n")

            Button("New Folder") { app.browser.beginNewFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!app.isBrowsing)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Move to Trash") { app.browser.trashSelection() }
                .keyboardShortcut(.delete)
                .disabled(!app.isBrowsing)
        }

        CommandGroup(after: .sidebar) {
            Button(app.showInspector ? "Hide Inspector" : "Show Inspector") { app.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
        }

        CommandMenu("Go") {
            Button("Back") { app.browser.active.goBack() }
                .keyboardShortcut("[")
                .disabled(!app.isBrowsing || !app.browser.active.canGoBack)
            Button("Forward") { app.browser.active.goForward() }
                .keyboardShortcut("]")
                .disabled(!app.isBrowsing || !app.browser.active.canGoForward)
            Button("Enclosing Folder") { app.browser.active.goUp() }
                .keyboardShortcut(.upArrow)
                .disabled(!app.isBrowsing || !app.browser.active.canGoUp)
            Divider()
            Button("Home") {
                app.selection = .browse
                app.browser.activeSide = .local
                app.browser.local.navigate(to: .home)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("My Drive") {
                app.selection = .browse
                app.browser.activeSide = .drive
                app.browser.drive.navigate(to: .myDrive)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!app.isSignedIn)
        }

        CommandMenu("Backup") {
            Button("Back Up Now") { app.backUpNow() }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!app.isSignedIn)
            Button("Stop All Backups") { app.backups.cancelAll() }
                .disabled(!app.backups.isAnyRunning)
            Divider()
            Button("Show History") {
                app.showMainWindow()
                app.selection = .history
            }
            .keyboardShortcut("y")
        }
    }
}
