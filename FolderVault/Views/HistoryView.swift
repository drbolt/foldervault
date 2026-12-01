import SwiftData
import SwiftUI

/// Every backup run, newest first.
struct HistoryView: View {
    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case problems = "Problems"
        var id: Self { self }
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \BackupRun.startedAt, order: .reverse) private var runs: [BackupRun]
    @State private var selection: BackupRun.ID?
    @State private var sortOrder = [KeyPathComparator(\BackupRun.startedAt, order: .reverse)]
    @State private var statusFilter: StatusFilter = .all
    @State private var selectedJobName: String?
    @State private var confirmingClear = false

    private var jobNames: [String] {
        Array(Set(runs.map(\.jobName))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filteredRuns: [BackupRun] {
        runs.filter { run in
            if let selectedJobName, run.jobName != selectedJobName { return false }
            if statusFilter == .problems {
                return run.status == .failed || run.status == .partial || !run.errors.isEmpty || !run.warnings.isEmpty
            }
            return true
        }
    }

    private var sortedRuns: [BackupRun] { filteredRuns.sorted(using: sortOrder) }
    private var selectedRun: BackupRun? { filteredRuns.first { $0.id == selection } }
    private var hasClearableRuns: Bool { runs.contains { $0.status != .running } }

    var body: some View {
        VStack(spacing: 0) {
            if !runs.isEmpty {
                filterBar
                Divider()
            }
            VSplitView {
                Table(sortedRuns, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Backup", value: \.jobName) { run in
                        Label {
                            Text(run.jobName)
                        } icon: {
                            Image(systemName: run.status.symbol)
                                .foregroundStyle(run.status.color)
                        }
                    }
                    .width(min: 140, ideal: 200)

                    TableColumn("Started", value: \.startedAt) { run in
                        Text(Formatting.date(run.startedAt))
                    }
                    .width(min: 120, ideal: 170)

                    TableColumn("Took", value: \.durationSeconds) { run in
                        Text(run.finishedAt.map { Formatting.duration(from: run.startedAt, to: $0) } ?? "—")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .width(min: 50, ideal: 70)

                    TableColumn("Result", value: \.displayResult) { run in
                        Text(run.displayResult)
                            .lineLimit(1)
                    }
                    .width(min: 160, ideal: 280)

                    TableColumn("Uploaded", value: \.bytesUploaded) { run in
                        Text(run.bytesUploaded > 0 ? Formatting.bytes(run.bytesUploaded) : "—")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .width(min: 60, ideal: 90)

                    TableColumn("Started By", value: \.startedByLabel) { run in
                        Text(run.startedByLabel)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 80)
                }
                .overlay {
                    if runs.isEmpty {
                        ContentUnavailableView("No Backups Yet", systemImage: "clock.arrow.circlepath", description: Text("Each time a backup runs, it's listed here."))
                    } else if sortedRuns.isEmpty {
                        ContentUnavailableView("No Matching Runs", systemImage: "line.3.horizontal.decrease.circle", description: Text("Try changing the filter above."))
                    }
                }
                .frame(minHeight: 200)

                if let run = selectedRun {
                    HistoryRunDetail(run: run)
                        .frame(minHeight: 120, idealHeight: 180)
                }
            }
        }
        .navigationTitle("History")
        .navigationSubtitle(runs.isEmpty ? "" : "\(sortedRuns.count) \(sortedRuns.count == 1 ? "run" : "runs")")
        .confirmationDialog("Clear backup history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { clearHistory() }
        } message: {
            Text("Removes finished entries from this list. Running backups and files in Google Drive aren't affected.")
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Filter", selection: $statusFilter) {
                ForEach(StatusFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)

            if jobNames.count > 1 {
                Picker("Backup", selection: $selectedJobName) {
                    Text("All Backups").tag(String?.none)
                    Divider()
                    ForEach(jobNames, id: \.self) { name in
                        Text(name).tag(String?.some(name))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 200)
            }

            Spacer()

            Button("Clear History…") { confirmingClear = true }
                .buttonStyle(.borderless)
                .disabled(!hasClearableRuns)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    private func clearHistory() {
        for run in runs where run.status != .running {
            modelContext.delete(run)
        }
        try? modelContext.save()
        selection = nil
    }
}

private struct HistoryRunDetail: View {
    let run: BackupRun

    var body: some View {
        List {
            Section("Run Summary") {
                LabeledContent("Backup", value: run.jobName)
                LabeledContent("Status") {
                    Label(run.status.title, systemImage: run.status.symbol)
                        .foregroundStyle(run.status.color)
                }
                if !run.summary.isEmpty {
                    LabeledContent("Changes", value: run.summary)
                }
                if run.uploaded > 0 || run.updated > 0 || run.trashed > 0 {
                    LabeledContent("Files", value: "\(run.uploaded) new · \(run.updated) updated · \(run.trashed) moved to trash")
                }
                if run.bytesUploaded > 0 {
                    LabeledContent("Uploaded", value: Formatting.bytes(run.bytesUploaded))
                }
            }
            if !run.errors.isEmpty {
                Section("Problems (\(run.errors.count))") {
                    ForEach(Array(run.errors.enumerated()), id: \.offset) { _, message in
                        Text(message).textSelection(.enabled)
                    }
                }
            }
            if !run.warnings.isEmpty {
                Section("Notes (\(run.warnings.count))") {
                    ForEach(Array(run.warnings.enumerated()), id: \.offset) { _, message in
                        Text(message).textSelection(.enabled)
                    }
                }
            }
        }
    }
}
