# FolderVault

A native macOS 27 app that backs up folders you choose to Google Drive on a schedule. It also has a two-pane, Finder-style browser: your Mac on the left, Google Drive on the right.

- **Backups mirror your folder.** New files are uploaded. A changed file is uploaded as a new version of the same Drive file, so Drive's version history (right-click › File information › Manage versions) keeps older copies for 30 days or the last 100 versions, unless you mark a version "Keep forever". Files you delete on the Mac go to Drive's trash, where they stay recoverable for 30 days.
- **A folder per Mac.** Unless you pick another place, backups go in **My Drive › FolderVault Backups › *your Mac's name***, so you can see which Mac each backup came from. The folder is found by a hidden tag, so renaming the Mac renames the folder rather than starting a new one.
- **Safety checks.** A backup never runs if its folder is missing (for example, an unplugged drive). If a run would trash a lot at once (more than 20% of the files and at least 10, or 500+), it stops and asks you first.
- **Schedules.** A backup can run manually, every few hours, daily, or weekly. A backup missed while the Mac was asleep or the app was closed runs as soon as it can. FolderVault stays in the menu bar when you close its window. **⌘Q** closes it and takes it out of the Dock, but it keeps running in the menu bar so scheduled backups still happen. Open it again from the menu bar icon (Open FolderVault), the Dock or Finder. To stop it completely, use **⌥⌘Q**, **Quit FolderVault** in the menu bar panel, or the Dock's Quit.
- **Browser.** Drag between the panes to upload or download. Drag within a pane to move. Drag from Finder to copy in. Drag a Drive file onto Finder to download it. Rename, New Folder, Move to Trash and Get Info work like in Finder. Google Docs, Sheets and Slides download as .docx, .xlsx and .pptx.

## One-time setup: a Google OAuth client ID

Google doesn't sign or approve apps for personal use. You just register a free client ID.

1. Go to <https://console.cloud.google.com> and create a project (any name).
2. **APIs & Services › Library**: enable **Google Drive API**.
3. **Google Auth Platform**:
   - **Branding**: an app name (it can't contain "Google") and your email.
   - **Audience**: User type **External**. Then click **Publish app** so the status is **In production**.
     > Keep it out of "Testing". In Testing, Google's sign-in expires every 7 days, which would quietly stop scheduled backups. You don't need to submit for verification: that's only required for apps offered to the public or to 100+ users.
   - **Data Access**: Add scope `https://www.googleapis.com/auth/drive`.
   - **Clients › Create client**: Application type **iOS** (Google uses this type for macOS apps too). Bundle ID `com.chase.FolderVault`.
4. Copy the client ID (it ends in `.apps.googleusercontent.com`) into a new file `Config/Secrets.xcconfig`:

   ```
   GOOGLE_CLIENT_ID = 1234567890-abc123.apps.googleusercontent.com
   ```

   `Config/Secrets.example.xcconfig` shows the format. `Secrets.xcconfig` is git-ignored.

When you first sign in, Google shows **"Google hasn't verified this app."** That's expected for a personal app. Click **Advanced**, then **Go to FolderVault (unsafe)**, and allow access. You can revoke access anytime at <https://myaccount.google.com/connections>.

## Build and run

To try changes, open `FolderVault.xcodeproj` in Xcode 27 and press ⌘R. Debug builds are signed with your Apple Development certificate and only meant for this Mac.

### Installing on any Mac

```bash
scripts/make-installer.sh
```

This builds a Release copy, signs it with your Developer ID certificate, packages it as `FolderVault-<version>.dmg` and copies it to `~/Downloads`. Open the disk image and drag FolderVault to Applications. Install from Applications before turning on **Settings › General › Open FolderVault at login**, so the login item points at a copy that stays put.

The script also notarizes the app, so other Macs open it without warnings, once you've saved your Apple notarization login (one time per Mac you build on):

1. At <https://account.apple.com>, go to **Sign-In and Security › App-Specific Passwords** and create one.
2. Run this, then paste the app-specific password when asked:

   ```bash
   xcrun notarytool store-credentials FolderVault --apple-id "you@example.com" --team-id 52CH463JMS
   ```

Without it, the copy is signed but not notarized. The first time you open it on another Mac, macOS blocks it. Go to **System Settings › Privacy & Security** and click **Open Anyway** (once).

Each Mac signs in to Google separately. FolderVault needs macOS 27, so Apple silicon only.

### macOS permissions you may see

- **Files and folders**: the first time FolderVault reads Desktop, Documents, Downloads, iCloud Drive or an external disk, macOS asks. Allow it.
- **Full Disk Access** (System Settings › Privacy & Security): only needed to back up protected places like `~/Library/Mail`.
- **Notifications**: requested the first time a backup finishes.
- **Login Items**: approve FolderVault in System Settings if it asks.

## Project layout

```
FolderVault.xcodeproj         Xcode project (folder-synchronized: new files are picked up automatically)
Config/                       Build settings, Info.plist, your Secrets.xcconfig
FolderVault/                  The app (SwiftUI)
  App/                        App entry, menus, AppModel, settings keys, app icon (Icon Composer .icon)
  Models/                     SwiftData: BackupJob, BackupRun
  Backup/                     BackupCoordinator (runs + approvals), BackupScheduler, notifications, login item
  Browser/                    Two-pane browser: panes, drag and drop, file operations
  Transfers/                  Upload/download queue and the floating progress pill
  Views/                      Main window, sidebar, inspector, backup detail, add-backup sheet, history
  MenuBar/, Settings/
Packages/FolderVaultCore/     Logic with no UI, tested with `swift test`
  Auth/                       Google sign-in (PKCE), token refresh, Keychain storage
  Drive/                      Drive API v3 client: listing, resumable uploads, downloads, retries
  Backup/                     Scanner, planner, engine, schedules, index
```

App data (the backup database, per-backup file indexes, pending upload sessions) is in `~/Library/Application Support/FolderVault`.

## Tests

```bash
cd Packages/FolderVaultCore && swift test
```

The tests cover the backup engine against an in-memory fake Drive:
- new, changed, touched-but-identical, renamed and deleted files and folders
- the deletion safety prompt, and a missing source folder
- rebuilding a lost index without re-uploading, and a backup folder trashed in Drive

They also cover the Drive client's requests (paging, query escaping, token refresh, rate-limit retries, multipart and resumable uploads with resume after an error, Google Docs export) and the schedule math.

## Limits

- Drive caps uploads at 750 GB per account per day.
- Symbolic links are skipped. App bundles and other packages are backed up as ordinary folders.
- If you rename or reorganize files inside the backup folder in Drive by hand, use **Check Google Drive on Next Backup** on that backup's page so FolderVault re-reads Drive instead of trusting its saved list.
