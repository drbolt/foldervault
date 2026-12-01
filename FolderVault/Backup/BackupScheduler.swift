import AppKit
import SwiftData
import FolderVaultCore

/// Runs backups when they're due. It sleeps until the next one, and checks again at
/// launch and whenever the Mac wakes, so a backup missed during sleep runs right away.
@MainActor
final class BackupScheduler {
    private let container: ModelContainer
    private let coordinator: BackupCoordinator
    private var loop: Task<Void, Never>?
    private var started = false

    /// The scheduler only starts backups while this returns true (signed in to Google).
    var canRun: () -> Bool = { false }

    init(container: ModelContainer, coordinator: BackupCoordinator) {
        self.container = container
        self.coordinator = coordinator
    }

    func start() {
        guard !started else { return }
        started = true
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reschedule() }
        }
        reschedule()
    }

    /// Call after anything that changes when backups are due.
    func reschedule() {
        guard started else { return }
        loop?.cancel()
        loop = Task { [weak self] in
            // Let a burst of changes settle (and the Mac finish waking) before checking.
            try? await Task.sleep(for: .seconds(2))
            while !Task.isCancelled {
                guard let self else { return }
                let wait = self.runDueBackups()
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Starts every backup that's due and returns how long to sleep before checking again.
    private func runDueBackups() -> TimeInterval {
        let now = Date.now
        let jobs = (try? container.mainContext.fetch(FetchDescriptor<BackupJob>())) ?? []
        let paused = UserDefaults.standard.bool(forKey: Preferences.pauseSchedules)

        if canRun(), !paused {
            for job in jobs where !coordinator.isRunning(job.id) {
                if let due = job.dueDate, due <= now {
                    coordinator.run(job, scheduled: true)
                }
            }
        }

        let next = jobs.compactMap(\.dueDate).filter { $0 > now }.min()
        // Check at least every 15 minutes in case the clock or time zone changed.
        return min(max(next?.timeIntervalSince(now) ?? 900, 5), 900)
    }
}
