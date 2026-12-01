# FolderVault — Handoff

*Written 2026-12-01. Last source change: 2026-12-01.*

FolderVault is a native macOS 27 app (SwiftUI + SwiftData, Swift 6, strict concurrency) that backs up chosen folders to Google Drive on a schedule. It also has a two-pane Finder-style browser, with this Mac on the left and Google Drive on the right. It is a personal, single-user app: it isn't sold or listed anywhere, and it has no server of its own.

**[README.md](README.md) is the user-facing reference.** It covers Google OAuth setup, building, installing, macOS permissions, the project layout and known limits. This file covers what a developer picking up the work needs on top of that.

---

## Status at a glance

| | |
|---|---|
| Version | **1.3 (build 4)**: `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `project.pbxproj` |
| Core tests | **45 tests in 5 suites, all passing** (`swift test`, run 2026-12-01) |
| Last installer | `build/installer/FolderVault-1.2.dmg`, built 2026-11-23 (predates 1.3 changes; re-run `scripts/make-installer.sh` to package 1.3) |
| Notarization | **Not notarized.** This Mac has no `FolderVault` notarytool keychain profile, and the DMG has no stapled ticket. Other Macs will block the app on first open until the user clicks Open Anyway. |
| Version control | GitHub: `https://github.com/drbolt/foldervault` |
| Known bugs | No TODO/FIXME comments in the code, and no open issues tracked anywhere. |

---

## Orientation

```
FolderVault/                 App target (SwiftUI). Folder-synchronized: new files are picked up automatically.
Packages/FolderVaultCore/    Logic with no UI: Auth, Drive client, backup engine. Tested with `swift test`.
Config/                      xcconfigs + Info.plist. Secrets.xcconfig holds the Google client ID (git-ignored, present on this Mac).
scripts/make-installer.sh    Release archive → Developer ID sign → (notarize) → DMG → ~/Downloads
site/                        Static homepage + privacy policy, for the Google OAuth consent screen's branding links
build/                       Git-ignored build output. Also contains menubar-cloud-icons.png (a design comparison sheet; see below)
```

Runtime data goes in `~/Library/Application Support/FolderVault/`: `FolderVault.store` (SwiftData), `Indexes/` (one file index per backup) and `ResumableUploads.json`. The Google token is in the login Keychain, under service `com.chase.FolderVault.google`.

### Where to start reading
1. [AppModel.swift](FolderVault/App/AppModel.swift): builds everything and wires the callbacks between parts. It also handles the account state machine and the Dock/menu bar switch for ⌘Q.
2. [BackupCoordinator.swift](FolderVault/Backup/BackupCoordinator.swift): starts runs, owns the deletion-approval queue, writes `BackupRun` history, and finds or creates the per-Mac Drive folder.
3. [BackupEngine.swift](Packages/FolderVaultCore/Sources/FolderVaultCore/Backup/BackupEngine.swift): the backup algorithm itself.
4. [DriveClient.swift](Packages/FolderVaultCore/Sources/FolderVaultCore/Drive/DriveClient.swift): the Drive v3 REST client.

---

## How a backup run works

`BackupScheduler` → `BackupCoordinator.run(job)` → `BackupEngine.run(snapshot)`:

1. **Source check.** If the folder is missing or inside `.Trash`, the run throws `sourceMissing` and touches nothing in Drive. This is the guard against "unplugged drive looks like everything was deleted."
2. **Resolve root.** The engine loads the job's local index and checks that the Drive root folder still exists and isn't trashed. If the index is empty or points at a different root, it rebuilds the index by walking Drive (`reconcile`), so a reinstall or new Mac doesn't re-upload everything. If the root is gone, it creates a new folder and uploads everything again, with a warning.
3. **Scan and plan.** `LocalScanner` applies the system exclusion patterns plus the job's and global exclusions. `BackupPlanner` diffs the scan against the index. A file with the same size but a different date goes into `filesToVerify` and is compared by MD5 before it's re-uploaded.
4. **Safety gate.** If the run would trash more than X% of files (with at least 10), or N or more files, the engine waits on `approveDeletions`. The coordinator queues approvals and shows them as a dialog in the main window, in the menu bar panel, and as a notification. Declining skips only the deletions.
5. **Execute.** The engine creates folders parent-first, then uploads with a task group (1–8 at a time, set in Settings). A changed file is uploaded as a new revision of the same Drive file ID. The engine checks the MD5 after each upload; a mismatch marks the entry size `-1` so the next run uploads it again. Finally it trashes removed files and the top-most removed folders. The index is saved every 50 uploads and on error or cancel.
6. **Finish.** The coordinator records the run in `BackupRun`, updates the job's `last*` fields, posts a notification and calls `onRunFinished` → `scheduler.reschedule()`.

**Drive layout.** By default a backup goes in `My Drive › FolderVault Backups › <Mac name> › <backup name>`. The folders are found by `appProperties` tags, not by name: `folderVaultRole=backups` and `folderVaultComputer=<ThisMac.id>`. `ThisMac.id` is a SHA-256 hash of the hardware UUID. If the Mac is renamed, its folder is renamed rather than duplicated.

**Uploads.** Files up to 5 MB use a multipart upload. Larger files use a resumable upload in 8 MB chunks, and the session URL is saved in `ResumableUploads.json` so an upload can resume after a crash. Retries use `RetryPolicy.standard`: 6 retries with backoff from 1 s to 32 s. On a 401 the client refreshes the token once.

**Scheduling.** The scheduler is a single sleeping `Task` loop that checks at least every 15 minutes, again 2 s after any change, and on wake from sleep. A failed run waits 30 minutes (`retryDelay`) before it is retried. In Debug builds, interval schedules offer 5 minutes.

---

## Behaviours that are deliberate (don't "fix" them)

- **⌘Q does not quit.** It closes the windows and sets `.accessory` activation policy, so the app stays in the menu bar and scheduled backups keep running. ⌥⌘Q, the menu bar panel's Quit and the Dock's Quit really do quit. Debug builds listen for a distributed notification, `com.chase.FolderVault.debug.closeToMenuBar`, so a script can trigger the ⌘Q behaviour.
- **Scheduled backups run only while the app is running.** There is no launch agent or background helper. Open-at-login (`SMAppService.mainApp`) is how it stays running.
- **App Sandbox is off and Hardened Runtime is on.** Without the sandbox, the app can back up any folder the user grants access to.
- **Full `drive` scope.** The browser needs it to see and reorganize everything. The Google Cloud project must be **In production**, not Testing; in Testing, refresh tokens expire every 7 days and scheduled backups silently stop.
- **The activity pill uses a hand-drawn `ProgressRing`, not `ProgressView`.** Inside the glass capsule, the AppKit spinner got an impossible minimum/maximum size as the pill came and went. AppKit then looped on window layout until the app crashed whenever a backup stopped or finished with the browser showing. Keep the SwiftUI ring. See the comment in [ActivityPill.swift](FolderVault/Transfers/ActivityPill.swift).
- **The menu bar icon is drawn into an `NSImage` at 1.1× the menu bar font size**, because SwiftUI ignores size modifiers in a `MenuBarExtra` label. The icon set (`icloud.fill` idle, `arrow.triangle.2.circlepath.icloud.fill` syncing, `exclamationmark.icloud.fill` needs attention) is option **B** from `build/menubar-cloud-icons.png`. That sheet's "Current" row, `externaldrive.badge.icloud`, is the old icon.
- **The inspector is at least 340 pt wide** so the toolbar search field (about 320 pt) doesn't hang over the browser.

---

## Gotchas

- **Changing the SwiftData schema can wipe the user's backups list.** If `ModelContainer` fails to open, `AppModel.makeContainer()` deletes the store and starts fresh. Adding optional properties or properties with defaults is safe. Renaming or retyping a property in `BackupJob` or `BackupRun` would erase every configured backup and all history; Drive data is untouched. If a non-lightweight change is ever needed, add a `VersionedSchema` / `SchemaMigrationPlan` first.
- **The engine trusts the index.** If someone reorganizes the backup folder in Drive by hand, the index is stale. The UI action **Check Google Drive on Next Backup** calls `forgetIndex`, which forces a reconcile on the next run.
- **Google Docs, Sheets and Slides files are skipped** during reconcile. The browser exports them as Office files on download.
- **Symlinks are skipped. Packages (.app bundles and the like) are backed up as plain folders.**
- **Signing.** Debug builds use Apple Development, and Release builds use Developer ID with `--timestamp`, both under team `52CH463JMS`. The installer script checks the signature (Developer ID, timestamp, hardened runtime, no `get-task-allow`) and aborts if any check fails. It also refuses to build without a Google client ID.

---

## Most recent work (2026-11-22 → 12-01)

- **Nov 22:** per-Mac backup folders (`ThisMac`, tagged folder lookup in `BackupCoordinator`), the add-backup sheet and model changes that go with them, browser pane and item tweaks, the installer script (notarization made optional), the `site/` privacy policy and homepage, and a README update.
- **Nov 23:** ⌘Q-to-menu-bar commands (`FolderVaultApp.swift`), the menu bar panel and icon, the activity pill crash fix (`ProgressRing`), and toolbar/layout polish in `MainWindow` and `BrowserView`. Then version 1.2 (build 3) was archived and packaged.
- **Dec 1 (v1.3, build 4):** bug fixes across `FolderVaultCore` and the app layer (sanitized Drive download filenames, APFS case-only renames and hidden extensions, external `.Trashes` guard, resumable upload retry/truncation safety, clean cancellation during reconcile and approval, accurate `needsAttention` status for cancelled vs. partial runs, orphaned History run cleanup, reactive settings and search cancellation handling) plus visual and UX polish (active-pane indicator, drop-target highlighting, Drive folder shortcut icons, multi-selection inspector, scrollable menu bar panel with active transfers and pause toggle, Drive folder picker improvements, sortable/filterable History).

---

## Suggested next steps

1. **Set up notarization on this Mac** (README › Installing on any Mac), then run `scripts/make-installer.sh` to build and package v1.3.
2. **Consider tests for the app layer.** The core package is well covered (45 tests). `BackupCoordinator`, `BackupScheduler`, `TransferQueue` and the browser models have no unit tests yet.

---

## Verify your setup

```bash
cd Packages/FolderVaultCore && swift test
```

```bash
open FolderVault.xcodeproj
```

```bash
scripts/make-installer.sh
```

Expect 45 passing tests. In Xcode, ⌘R runs a Debug build. If Settings › Account says "Setup needed", `Config/Secrets.xcconfig` is missing or empty.
