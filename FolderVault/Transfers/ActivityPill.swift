import SwiftUI
import FolderVaultCore

/// A small floating Liquid Glass capsule that appears while files move.
/// Clicking it opens the inspector with the details. It's the only custom glass in the app;
/// everything else uses standard controls that get the system's glass automatically.
struct ActivityPill: View {
    @Environment(AppModel.self) private var app
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Summary: Equatable {
        var title: String
        var detail: String
        var fraction: Double?
        var needsAttention: Bool = false
    }

    private var summary: Summary? {
        if let approval = app.backups.pendingApproval {
            return Summary(
                title: "Approval needed",
                detail: "“\(approval.jobName)” · \(approval.removing) files",
                fraction: nil,
                needsAttention: true
            )
        }

        var titles: [String] = []
        var completed: Int64 = 0
        var total: Int64 = 0
        var hasUnknownTransferSizes = false

        let transfers = app.transfers.active
        if !transfers.isEmpty {
            let uploads = transfers.filter { $0.direction == .upload }.count
            let downloads = transfers.count - uploads
            if uploads > 0 { titles.append("Uploading \(uploads) \(uploads == 1 ? "item" : "items")") }
            if downloads > 0 { titles.append("Downloading \(downloads) \(downloads == 1 ? "item" : "items")") }
            for transfer in transfers {
                completed += transfer.completedBytes
                total += transfer.totalBytes
                if transfer.hasUnknownSizes { hasUnknownTransferSizes = true }
            }
        }
        if let backup = app.backups.combinedProgress {
            let count = app.backups.progress.count
            titles.append(count == 1 ? "Backing up" : "Running \(count) backups")
            completed += backup.bytesUploaded
            total += backup.totalBytes
            if transfers.isEmpty, total == 0 {
                return Summary(title: titles.joined(separator: " · "), detail: backup.detailText, fraction: backup.fractionCompleted)
            }
        }
        guard !titles.isEmpty else { return nil }
        let detail: String
        let fraction: Double?
        if total > 0, !hasUnknownTransferSizes {
            detail = "\(Formatting.bytes(min(completed, total))) of \(Formatting.bytes(total))"
            fraction = min(Double(completed) / Double(total), 1)
        } else if completed > 0 {
            detail = "\(Formatting.bytes(completed)) transferred"
            fraction = nil
        } else {
            detail = "Preparing…"
            fraction = nil
        }
        return Summary(title: titles.joined(separator: " · "), detail: detail, fraction: fraction)
    }

    var body: some View {
        let summary = summary
        Group {
            if let summary {
                GlassEffectContainer {
                    Button {
                        app.showInspector = true
                    } label: {
                        HStack(spacing: 10) {
                            if summary.needsAttention {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .frame(width: 16, height: 16)
                            } else {
                                ProgressRing(fraction: summary.fraction)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(summary.title)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(summary.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .monospacedDigit()
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .help("Show activity in the inspector")
                }
                .opacity(appearsActive ? 1 : 0.7)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth, value: summary != nil)
    }
}

/// The pill's progress indicator, drawn in SwiftUI rather than with ProgressView.
/// Inside the glass capsule, the AppKit spinner behind ProgressView got an impossible size
/// (its minimum larger than its maximum) as the pill came or went. AppKit then kept
/// redoing the window's layout until it gave up and crashed the app, which happened
/// whenever a backup was stopped or finished with the browser showing.
private struct ProgressRing: View {
    var fraction: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            if let fraction {
                Circle()
                    .stroke(.quaternary, lineWidth: lineWidth)
                arc(to: max(fraction, 0.02))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth, value: fraction)
            } else if reduceMotion {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tint)
            } else {
                Circle()
                    .stroke(.quaternary, lineWidth: lineWidth)
                TimelineView(.animation) { context in
                    let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    arc(to: 0.3)
                        .rotationEffect(.degrees(turn * 360))
                }
            }
        }
        .padding(lineWidth / 2)
        .frame(width: 16, height: 16)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded())) percent" } ?? "In progress")
    }

    private func arc(to end: Double) -> some View {
        Circle()
            .trim(from: 0, to: end)
            .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
    }
}
