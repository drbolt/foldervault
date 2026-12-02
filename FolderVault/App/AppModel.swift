import AuthenticationServices
import Observation
import SwiftData
import SwiftUI
import FolderVaultCore

enum SidebarItem: Hashable {
    case browse
    case history
    case backup(UUID)
}

/// App-wide state: the Google account, the database, and the pieces that do the work.
@MainActor @Observable
final class AppModel {
    enum AccountState: Equatable {
        /// No OAuth client ID has been added to Config/Secrets.xcconfig yet.
        case notConfigured
        case checking
        case signedOut
        case signingIn
        case signedIn
        /// Google revoked or expired the saved sign-in.
        case needsSignInAgain
    }

    private(set) var accountState: AccountState
    private(set) var about: DriveAbout?
    private(set) var menuBarNeedsAttention = false
    var selection: SidebarItem? = .browse
    var showInspector = false
    var isAddingBackup = false
    var addBackupFolder: URL?
    var alert: AppAlert?

    let container: ModelContainer
    let configuration: OAuthConfiguration?
    let auth: AuthService?
    let drive: DriveClient?
    let transfers: TransferQueue
    let backups: BackupCoordinator
    let browser: BrowserModel
    let scheduler: BackupScheduler
    let notifier: Notifier
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored var openSettingsWindow: (() -> Void)?
    @ObservationIgnored var closeMenuBarPopover: (() -> Void)?
    @ObservationIgnored private var statusBar: StatusBarController?
    @ObservationIgnored private var lastAboutRefresh: Date = .distantPast

    /// The running app's model, for the app delegate (which SwiftUI creates separately).
    static weak var current: AppModel?

    init() {
        Preferences.registerDefaults()
        container = Self.makeContainer()
        notifier = Notifier()

        let clientID = Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? ""
        configuration = OAuthConfiguration(clientID: clientID)
        if let configuration {
            let storage = KeychainTokenStorage(service: (Bundle.main.bundleIdentifier ?? "FolderVault") + ".google", account: "default")
            let auth = AuthService(configuration: configuration, storage: storage)
            self.auth = auth
            drive = DriveClient(tokens: auth, resumeStore: ResumableUploadStore(fileURL: AppPaths.resumableUploads))
            accountState = .checking
        } else {
            auth = nil
            drive = nil
            accountState = .notConfigured
        }

        transfers = TransferQueue(drive: drive)
        backups = BackupCoordinator(container: container, drive: drive, notifier: notifier)
        browser = BrowserModel(drive: drive, transfers: transfers)
        scheduler = BackupScheduler(container: container, coordinator: backups)
        DragExport.shared.setDrive(drive)

        transfers.onFinished = { [weak self] transfer in
            self?.browser.transferFinished(into: transfer.destination)
            if case .drive = transfer.destination {
                Task { await self?.refreshAbout(force: true) }
            }
        }
        transfers.onError = { [weak self] error in self?.noteAuthenticationProblem(error) }
        backups.onAuthenticationFailure = { [weak self] in self?.accountState = .needsSignInAgain }
        backups.onRunFinished = { [weak self] in
            self?.refreshMenuBarAttention()
            self?.scheduler.reschedule()
            Task { await self?.refreshAbout(force: true) }
        }
        browser.onError = { [weak self] error, title in self?.present(error, title: title) }
        browser.onDriveMutation = { [weak self] in Task { await self?.refreshAbout(force: true) } }
        browser.drive.onError = { [weak self] error in self?.noteAuthenticationProblem(error) }
        scheduler.canRun = { [weak self] in self?.accountState == .signedIn }
        notifier.onOpen = { [weak self] in self?.showMainWindow() }

        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshAbout() }
        }

        Self.current = self
        #if DEBUG
        // Lets a script try ⌘Q's behavior in Debug builds (Release builds don't listen for this).
        _ = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.chase.FolderVault.debug.closeToMenuBar"), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppModel.current?.moveToMenuBar() }
        }
        #endif
        Task { await start() }
    }

    private static func makeContainer() -> ModelContainer {
        let configuration = ModelConfiguration(url: AppPaths.store)
        do {
            return try ModelContainer(for: BackupJob.self, BackupRun.self, configurations: configuration)
        } catch {
            // The database couldn't be opened (for example, after an incompatible change). Start fresh.
            for suffix in ["", "-shm", "-wal"] {
                try? FileManager.default.removeItem(at: URL(filePath: AppPaths.store.path + suffix))
            }
            return try! ModelContainer(for: BackupJob.self, BackupRun.self, configurations: configuration)
        }
    }

    private func start() async {
        backups.cleanupOrphanedRuns()
        refreshMenuBarAttention()
        installStatusBar()
        if let auth {
            accountState = await auth.hasSavedSignIn ? .signedIn : .signedOut
            if accountState == .signedIn {
                browser.signedIn()
                await refreshAbout(force: true)
            }
        }
        scheduler.start()
    }

    func installStatusBar() {
        guard statusBar == nil else { return }
        statusBar = StatusBarController(app: self)
    }

    func refreshMenuBarAttention() {
        let jobs = (try? container.mainContext.fetch(FetchDescriptor<BackupJob>())) ?? []
        menuBarNeedsAttention = jobs.contains(where: \.needsAttention)
    }

    // MARK: Account

    var isSignedIn: Bool { accountState == .signedIn }
    var isBrowsing: Bool { selection == .browse || selection == nil }

    func signIn(using session: WebAuthenticationSession) async {
        guard let auth, let configuration else { return }
        accountState = .signingIn
        let request = await auth.makeAuthorizationRequest()
        do {
            let callback = try await session.authenticate(
                using: request.url,
                callback: .customScheme(configuration.callbackScheme),
                preferredBrowserSession: nil,
                additionalHeaderFields: [:]
            )
            try await auth.completeSignIn(callbackURL: callback, request: request)
            accountState = .signedIn
            browser.signedIn()
            scheduler.reschedule()
            await refreshAbout(force: true)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            accountState = .signedOut
        } catch {
            accountState = .signedOut
            present(error, title: "Couldn't sign in to Google")
        }
    }

    func signOut() async {
        backups.cancelAll()
        transfers.cancelAll()
        await auth?.signOut()
        about = nil
        lastAboutRefresh = .distantPast
        accountState = .signedOut
        browser.signedOut()
    }

    func refreshAbout(force: Bool = false) async {
        guard let drive, isSignedIn else { return }
        if !force, Date.now.timeIntervalSince(lastAboutRefresh) < 30 { return }
        do {
            about = try await drive.about()
            lastAboutRefresh = .now
        } catch {
            noteAuthenticationProblem(error)
        }
    }

    private func noteAuthenticationProblem(_ error: any Error) {
        if let error = error as? DriveError, error == .reauthenticationRequired || error == .notSignedIn {
            accountState = auth == nil ? .notConfigured : .needsSignInAgain
        }
    }

    func present(_ error: any Error, title: String) {
        noteAuthenticationProblem(error)
        alert = AppAlert(title: title, message: error.localizedDescription)
    }

    // MARK: Backups

    func beginAddBackup(_ folder: URL? = nil) {
        addBackupFolder = folder
        isAddingBackup = true
    }

    @discardableResult
    func addBackup(name: String, folder: URL, destination: DriveFolderChoice?, schedule: BackupSchedule, runNow: Bool) -> BackupJob {
        let job = BackupJob(
            name: name, sourceURL: folder,
            parentFolderID: destination?.id,
            parentFolderPath: destination?.path ?? BackupCoordinator.defaultDestinationPath,
            schedule: schedule
        )
        container.mainContext.insert(job)
        try? container.mainContext.save()
        selection = .backup(job.id)
        if runNow { backups.run(job) }
        scheduler.reschedule()
        return job
    }

    func deleteBackup(_ job: BackupJob) {
        let jobID = job.id
        backups.cancel(jobID)
        if selection == .backup(jobID) { selection = .browse }
        container.mainContext.delete(job)
        try? container.mainContext.save()
        refreshMenuBarAttention()
        Task { await backups.forgetIndex(for: jobID) }
        scheduler.reschedule()
    }

    /// The toolbar's Back Up Now: the selected backup, or all of them.
    func backUpNow() {
        if case .backup(let id) = selection,
           let job = try? container.mainContext.fetch(FetchDescriptor<BackupJob>(predicate: #Predicate { $0.id == id })).first {
            backups.run(job)
        } else {
            backups.runAll()
        }
    }

    // MARK: Dock and menu bar

    /// ⌘Q: closes FolderVault's windows and takes it out of the Dock. It keeps running in the
    /// menu bar, so scheduled backups still happen. `showMainWindow()` brings it back.
    func moveToMenuBar() {
        closeMenuBarPopover?()
        // Leave the menu bar panel alone; it's a panel, not a titled window.
        for window in NSApp.windows where window.isVisible && window.styleMask.contains(.titled) && !(window is NSPanel) {
            window.close()
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.deactivate()
    }

    func showMainWindow() {
        closeMenuBarPopover?()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
        // SwiftUI names the window "main-AppWindow-1" or similar.
        if let window = NSApp.windows.first(where: { ($0.identifier?.rawValue ?? "").hasPrefix("main") && $0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
    }

    func showSettingsWindow() {
        closeMenuBarPopover?()
        NSApp.activate()
        if let openSettingsWindow {
            openSettingsWindow()
        } else {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }
}

struct DriveFolderChoice: Hashable {
    var id: String
    var path: String
}
