import SwiftUI
import FolderVaultCore

struct AddBackupSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let initialFolder: URL?

    @State private var folder: URL?
    @State private var name = ""
    @State private var destination: DriveFolderChoice?
    @State private var schedule = BackupSchedule.daily(hour: 2, minute: 0)
    @State private var backUpNow = true
    @State private var choosingFolder = false
    @State private var choosingDestination = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Folder") {
                        HStack {
                            if let folder {
                                Label(Formatting.abbreviatedPath(folder.path), systemImage: "folder")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else {
                                Text("None chosen").foregroundStyle(.secondary)
                            }
                            Button("Choose…") { choosingFolder = true }
                        }
                    }
                    TextField("Name in Google Drive", text: $name, prompt: Text("Documents"))
                } header: {
                    Text("Back Up")
                }

                Section {
                    LabeledContent("Location") {
                        HStack {
                            Text(destination?.path ?? BackupCoordinator.defaultDestinationPath)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Button("Change…") { choosingDestination = true }
                                .disabled(!app.isSignedIn)
                        }
                    }
                } header: {
                    Text("Save In Google Drive")
                } footer: {
                    Text("A folder named “\(name.isEmpty ? "…" : name)” is created here and kept matching the folder on your Mac. Files you delete on the Mac go to the trash in Drive.")
                }

                Section("Schedule") {
                    SchedulePicker(schedule: $schedule)
                }

                Section {
                    Toggle("Start the first backup now", isOn: $backUpNow)
                        .disabled(!app.isSignedIn)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Backup") { add() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(folder == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 500)
        .onAppear {
            if folder == nil, let initialFolder { use(initialFolder) }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { use(url) }
        }
        .sheet(isPresented: $choosingDestination) {
            DriveFolderPicker { destination = $0 }
        }
    }

    private func use(_ url: URL) {
        let previousDefault = folder?.lastPathComponent
        folder = url
        if name.isEmpty || name == previousDefault { name = url.lastPathComponent }
    }

    private func add() {
        guard let folder else { return }
        app.addBackup(
            name: name.trimmingCharacters(in: .whitespaces),
            folder: folder,
            destination: destination,
            schedule: schedule,
            runNow: backUpNow && app.isSignedIn
        )
        dismiss()
    }
}

/// Lets you pick a folder in Google Drive by clicking through your folders.
struct DriveFolderPicker: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let onChoose: (DriveFolderChoice) -> Void

    @State private var trail: [DriveFile] = []
    @State private var folders: [DriveFile] = []
    @State private var selection: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var creatingFolder = false
    @State private var newFolderName = "untitled folder"

    private var currentID: String { trail.last?.browsableFolderID ?? "root" }
    private var currentName: String { trail.last?.name ?? "My Drive" }
    private var currentPath: String { (["My Drive"] + trail.map(\.name)).joined(separator: " › ") }
    private var selectedFolder: DriveFile? {
        guard let selection else { return nil }
        return folders.first { $0.id == selection }
    }
    private var chosenID: String { selectedFolder?.browsableFolderID ?? currentID }
    private var chosenName: String { selectedFolder?.name ?? currentName }
    private var chosenPath: String {
        if let selectedFolder { return "\(currentPath) › \(selectedFolder.name)" }
        return currentPath
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Back", systemImage: "chevron.left") { _ = trail.popLast() }
                    .labelStyle(.iconOnly)
                    .disabled(trail.isEmpty)
                Text(currentPath)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button("New Folder", systemImage: "folder.badge.plus") {
                    newFolderName = "untitled folder"
                    creatingFolder = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .help("New Folder in “\(currentName)”")
            }
            .padding(12)

            Divider()

            List(folders, selection: $selection) { folder in
                Label(folder.name, systemImage: folder.isShortcut ? "folder.badge.gearshape" : "folder")
                    .tag(folder.id)
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first, let folder = folders.first(where: { $0.id == id }) { trail.append(folder) }
            }
            .overlay {
                if let errorMessage {
                    ContentUnavailableView {
                        Label("Can't Load Folders", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if folders.isEmpty, !isLoading {
                    ContentUnavailableView("No Folders Inside", systemImage: "folder", description: Text("You can choose “\(currentName)” itself."))
                }
            }

            Divider()

            HStack {
                if let selectedFolder {
                    Button("Open") { trail.append(selectedFolder) }
                } else {
                    Text("Double-click a folder to open it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Choose “\(chosenName)”") {
                    onChoose(DriveFolderChoice(id: chosenID, path: chosenPath))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
            }
            .padding(12)
        }
        .frame(width: 480, height: 440)
        .task(id: currentID) { await load() }
        .alert("New Folder", isPresented: $creatingFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") { Task { await createFolder() } }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a new folder inside “\(currentName)”.")
        }
    }

    private func load() async {
        guard let drive = app.drive else { return }
        isLoading = true
        errorMessage = nil
        selection = nil
        defer { isLoading = false }
        do {
            let loaded = try await drive.children(ofFolder: currentID)
                .filter { $0.browsableFolderID != nil }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            guard !Task.isCancelled else { return }
            folders = loaded
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled else { return }
            folders = []
            errorMessage = error.localizedDescription
        }
    }

    private func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let drive = app.drive else { return }
        isLoading = true
        do {
            let created = try await drive.createFolder(name: name, parentID: currentID)
            await load()
            selection = created.id
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
}
