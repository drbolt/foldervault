import SwiftData
import SwiftUI
import FolderVaultCore

struct BackupDetailView: View {
    @Query private var jobs: [BackupJob]

    init(jobID: UUID) {
        _jobs = Query(filter: #Predicate<BackupJob> { $0.id == jobID })
    }

    var body: some View {
        if let job = jobs.first {
            BackupJobForm(job: job)
                .id(job.id)
        } else {
            ContentUnavailableView("Backup Not Found", systemImage: "questionmark.folder")
        }
    }
}

private struct BackupJobForm: View {
    @Environment(AppModel.self) private var app
    @Bindable var job: BackupJob
    @Query private var runs: [BackupRun]
    @AppStorage(Preferences.pauseSchedules) private var pauseSchedules = false
    @State private var nameDraft = ""
    @State private var exclusionsText = ""
    @State private var choosingSource = false
    @State private var pendingSourceURL: URL?
    @State private var confirmingDelete = false
    @State private var confirmingReset = false

    init(job: BackupJob) {
        self.job = job
        let jobID = job.id
        var descriptor = FetchDescriptor<BackupRun>(
            predicate: #Predicate { $0.jobID == jobID },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        _runs = Query(descriptor)
    }

    private var isRunning: Bool { app.backups.isRunning(job.id) }
    private var lastRun: BackupRun? { runs.first }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            formContent(now: context.date)
        }
    }

    private func formContent(now: Date) -> some View {
        Form {
            Section {
                header(now: now)
            }

            Section("Folder on This Mac") {
                LabeledContent("Folder") {
                    HStack {
                        Text(job.displayPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("Show in Finder", systemImage: "arrow.up.forward.app") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: job.sourcePath)])
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Show in Finder")
                    }
                }
                Button("Choose a Different Folder…") { choosingSource = true }
                    .disabled(isRunning)
            }

            Section("Google Drive") {
                LabeledContent("Saved in", value: job.drivePath)
                if let folderID = job.driveFolderID {
                    if let url = URL(string: "https://drive.google.com/drive/folders/\(folderID)") {
                        Button("Open in Google Drive") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("Show in Browser Pane") {
                        app.selection = .browse
                        app.browser.activeSide = .drive
                        app.browser.drive.navigate(to: .driveFolder(id: folderID, name: job.name))
                    }
                    .disabled(!app.isSignedIn)
                }
            }

            Section {
                SchedulePicker(schedule: $job.schedule)
                Toggle("Back up on this schedule", isOn: $job.isScheduleEnabled)
                    .disabled(job.schedule == .manual)
                LabeledContent("Next backup", value: nextBackupText(now: now))
            } header: {
                Text("Schedule")
            } footer: {
                Text("If your Mac is asleep or FolderVault isn't running at the scheduled time, the backup runs as soon as it can.")
            }

            Section {
                TextField("Patterns", text: $exclusionsText, prompt: Text("node_modules\n*.tmp"), axis: .vertical)
                    .lineLimit(3...8)
                    .labelsHidden()
                    .font(.body.monospaced())
            } header: {
                Text("Skip These")
            } footer: {
                Text("One name or pattern per line. Use * as a wildcard. .DS_Store and other macOS system files are always skipped, plus anything set in Settings.")
            }

            Section("Last Backup") {
                if let run = lastRun {
                    LastRunSummary(run: run)
                } else {
                    Text("This folder hasn't been backed up yet.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("Check Google Drive on Next Backup") { confirmingReset = true }
                    .disabled(isRunning)
                Button("Delete Backup…", role: .destructive) { confirmingDelete = true }
            } footer: {
                Text("Checking re-reads the backup folder in Drive instead of trusting what FolderVault remembers. Use it if you changed files in Drive by hand.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(job.name)
        .navigationSubtitle(job.schedule.summary)
        .onAppear {
            nameDraft = job.name
            exclusionsText = job.exclusions.joined(separator: "\n")
        }
        .onChange(of: nameDraft) {
            let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != job.name {
                job.name = trimmed
            }
        }
        .onChange(of: exclusionsText) { job.exclusions = Preferences.lines(exclusionsText) }
        .onChange(of: job.schedule) { app.scheduler.reschedule() }
        .onChange(of: job.isScheduleEnabled) { app.scheduler.reschedule() }
        .fileImporter(isPresented: $choosingSource, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                if job.driveFolderID != nil {
                    pendingSourceURL = url
                } else {
                    job.setSource(url)
                }
            }
        }
        .confirmationDialog(
            pendingSourceURL.map { "Use “\($0.lastPathComponent)” for “\(job.name)”?" } ?? "Change Source Folder?",
            isPresented: Binding(get: { pendingSourceURL != nil }, set: { if !$0 { pendingSourceURL = nil } }),
            titleVisibility: .visible,
            presenting: pendingSourceURL
        ) { url in
            Button("Keep Backup Index (Same Folder Moved)") {
                job.setSource(url)
                pendingSourceURL = nil
            }
            Button("Re-check Drive on Next Backup") {
                job.setSource(url)
                pendingSourceURL = nil
                Task { await app.backups.forgetIndex(for: job.id) }
            }
            Button("Cancel", role: .cancel) {
                pendingSourceURL = nil
            }
        } message: { _ in
            Text("If you moved the same folder to another location or disk, keep the existing index. If this is a different folder, re-checking Drive avoids treating the old folder's files as deleted.")
        }
        .confirmationDialog("Delete “\(job.name)”?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Backup", role: .destructive) { app.deleteBackup(job) }
        } message: {
            Text("FolderVault stops backing up this folder. Nothing is deleted from your Mac or from Google Drive.")
        }
        .confirmationDialog("Check Google Drive on the next backup?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Check on Next Backup") {
                Task { await app.backups.forgetIndex(for: job.id) }
            }
        } message: {
            Text("The next backup reads every file in “\(job.name)” in Google Drive and compares it to this Mac. Files that already match aren't uploaded again.")
        }
    }

    private func header(now: Date) -> some View {
        HStack(spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: job.sourcePath))
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                if job.driveFolderID == nil {
                    TextField("Backup Name", text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.title3.weight(.semibold))
                        .onSubmit {
                            if nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                nameDraft = job.name
                            }
                        }
                } else {
                    Text(job.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .help("The name of the folder in Google Drive. Rename it in Google Drive if you want to change it.")
                }
                statusLine(now: now)
            }
            Spacer()
            if isRunning {
                Button("Stop", systemImage: "stop.fill") { app.backups.cancel(job.id) }
            } else {
                Button("Back Up Now", systemImage: "arrow.clockwise.icloud") { app.backups.run(job) }
                    .buttonStyle(.glassProminent)
                    .disabled(!app.isSignedIn)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func statusLine(now: Date) -> some View {
        if let progress = app.backups.progress[job.id] {
            HStack(spacing: 8) {
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction).frame(width: 140)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(progress.detailText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if let success = job.lastSuccessAt {
            let _ = now
            Text("Backed up \(Formatting.relative(success))")
                .foregroundStyle(.secondary)
        } else {
            Text("Not backed up yet")
                .foregroundStyle(.secondary)
        }
    }

    private func nextBackupText(now: Date) -> String {
        guard job.isScheduleEnabled, job.schedule != .manual else { return "Only when you choose Back Up Now" }
        if pauseSchedules { return "Paused in Settings" }
        guard let due = job.dueDate else { return "—" }
        return due <= now ? "As soon as possible" : Formatting.date(due)
    }
}

private struct LastRunSummary: View {
    let run: BackupRun

    var body: some View {
        LabeledContent("Result") {
            Label(run.status.title, systemImage: run.status.symbol)
                .foregroundStyle(run.status.color)
        }
        LabeledContent("Started", value: Formatting.date(run.startedAt))
        if let finished = run.finishedAt {
            LabeledContent("Took", value: Formatting.duration(from: run.startedAt, to: finished))
        }
        if !run.summary.isEmpty {
            LabeledContent("Changes", value: run.summary)
        }
        if run.bytesUploaded > 0 {
            LabeledContent("Uploaded", value: Formatting.bytes(run.bytesUploaded))
        }
        if !run.errors.isEmpty {
            DisclosureGroup("\(run.errors.count) \(run.errors.count == 1 ? "problem" : "problems")") {
                ForEach(Array(run.errors.enumerated()), id: \.offset) { _, message in
                    Text(message).font(.callout).textSelection(.enabled)
                }
            }
        }
        if !run.warnings.isEmpty {
            DisclosureGroup("\(run.warnings.count) \(run.warnings.count == 1 ? "note" : "notes")") {
                ForEach(Array(run.warnings.enumerated()), id: \.offset) { _, message in
                    Text(message).font(.callout).textSelection(.enabled)
                }
            }
        }
    }
}

extension BackupRun.Status {
    var color: Color {
        switch self {
        case .running: .accentColor
        case .succeeded: .green
        case .partial: .orange
        case .failed: .red
        case .cancelled: .secondary
        }
    }
}
