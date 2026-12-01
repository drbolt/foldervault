import Foundation
import Testing
@testable import FolderVaultCore

@Suite("Backup planner")
struct BackupPlannerTests {
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func detectsNewChangedTouchedAndRemoved() {
        let local = LocalSnapshot(
            folders: ["", "docs", "docs/new"],
            files: [
                "same.txt": .init(size: 1, modified: date),
                "changed.txt": .init(size: 5, modified: date),
                "touched.txt": .init(size: 3, modified: date.addingTimeInterval(500)),
                "docs/new/file.txt": .init(size: 2, modified: date),
            ]
        )
        let index = BackupIndex(
            rootFolderID: "root",
            folders: ["docs": "d", "old": "o", "old/inner": "oi"],
            files: [
                "same.txt": .init(driveID: "1", size: 1, modified: date.addingTimeInterval(0.4), md5: "x"),
                "changed.txt": .init(driveID: "2", size: 4, modified: date, md5: "y"),
                "touched.txt": .init(driveID: "3", size: 3, modified: date, md5: "z"),
                "gone.txt": .init(driveID: "4", size: 1, modified: date, md5: nil),
                "old/a.txt": .init(driveID: "5", size: 1, modified: date, md5: nil),
                "old/inner/b.txt": .init(driveID: "6", size: 1, modified: date, md5: nil),
            ]
        )

        let plan = BackupPlanner.plan(local: local, index: index)

        #expect(plan.foldersToCreate == ["docs/new"])
        #expect(plan.filesToUpload == ["docs/new/file.txt"])
        #expect(plan.filesToUpdate == ["changed.txt"])
        #expect(plan.filesToVerify == ["touched.txt"])
        #expect(plan.unchangedCount == 1)
        #expect(plan.foldersToTrash == ["old"])
        #expect(plan.filesToTrash == ["gone.txt"])
        #expect(plan.removedFileCount == 3)
    }

    @Test func foldersAreCreatedParentsFirst() {
        let local = LocalSnapshot(folders: ["", "a/b/c", "a", "a/b", "z"])
        let plan = BackupPlanner.plan(local: local, index: BackupIndex(rootFolderID: "root"))
        #expect(plan.foldersToCreate == ["a", "z", "a/b", "a/b/c"])
    }

    @Test func unknownSizeForcesUpload() {
        let local = LocalSnapshot(files: ["f": .init(size: 3, modified: date)])
        let index = BackupIndex(rootFolderID: "r", files: ["f": .init(driveID: "1", size: -1, modified: date, md5: nil)])
        #expect(BackupPlanner.plan(local: local, index: index).filesToUpdate == ["f"])
    }

    @Test(arguments: [
        (removed: 0, total: 100, asks: false),
        (removed: 5, total: 10, asks: false),     // under the minimum count
        (removed: 15, total: 100, asks: false),   // under 20%
        (removed: 25, total: 100, asks: true),
        (removed: 500, total: 100_000, asks: true),
    ])
    func safetyLimits(removed: Int, total: Int, asks: Bool) {
        #expect(DeletionSafetyLimits().requiresConfirmation(removing: removed, of: total) == asks)
    }

    @Test func exclusionPatterns() {
        let rules = ExclusionRules.withSystemPatterns(["node_modules", "*.tmp", "Projects/*/build"])
        #expect(rules.excludes(name: ".DS_Store", relativePath: "a/.DS_Store"))
        #expect(rules.excludes(name: "._thing", relativePath: "._thing"))
        #expect(rules.excludes(name: "node_modules", relativePath: "x/node_modules"))
        #expect(rules.excludes(name: "a.tmp", relativePath: "a.tmp"))
        #expect(rules.excludes(name: "build", relativePath: "Projects/App/build"))
        #expect(!rules.excludes(name: "build", relativePath: "Other/build"))
        #expect(!rules.excludes(name: "notes.txt", relativePath: "notes.txt"))
    }
}

@Suite("Schedules")
struct BackupScheduleTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    func date(_ string: String) -> Date {
        var style = Date.ISO8601FormatStyle()
        style.timeZone = calendar.timeZone
        return try! style.parse(string)
    }

    @Test func intervalCountsFromLastSuccess() {
        let schedule = BackupSchedule.interval(minutes: 120)
        #expect(schedule.nextRun(after: date("2026-11-20T10:00:00-08:00"), calendar: calendar) == date("2026-11-20T12:00:00-08:00"))
    }

    @Test func dailyRunsAtTheNextMatchingTime() {
        let schedule = BackupSchedule.daily(hour: 2, minute: 30)
        #expect(schedule.nextRun(after: date("2026-11-20T10:00:00-08:00"), calendar: calendar) == date("2026-11-21T02:30:00-08:00"))
        #expect(schedule.nextRun(after: date("2026-11-20T01:00:00-08:00"), calendar: calendar) == date("2026-11-20T02:30:00-08:00"))
    }

    @Test func weeklyRunsOnTheChosenDay() {
        // 2026-11-20 is a Friday; weekday 2 is Monday.
        let schedule = BackupSchedule.weekly(weekday: 2, hour: 9, minute: 0)
        #expect(schedule.nextRun(after: date("2026-11-20T10:00:00-08:00"), calendar: calendar) == date("2026-11-23T09:00:00-08:00"))
    }

    @Test func missedBackupIsDueImmediately() {
        let schedule = BackupSchedule.daily(hour: 2, minute: 0)
        let due = schedule.dueDate(lastSuccess: date("2026-11-18T02:00:00-08:00"), lastAttempt: nil, lastAttemptFailed: false, created: .distantPast, calendar: calendar)
        #expect(due == date("2026-11-19T02:00:00-08:00"))
        #expect(due! < date("2026-11-20T10:00:00-08:00"))
    }

    @Test func failedAttemptWaitsBeforeRetrying() {
        let schedule = BackupSchedule.interval(minutes: 60)
        let attempt = date("2026-11-20T10:00:00-08:00")
        let due = schedule.dueDate(lastSuccess: date("2026-11-20T08:00:00-08:00"), lastAttempt: attempt, lastAttemptFailed: true, created: .distantPast, calendar: calendar)
        #expect(due == attempt.addingTimeInterval(30 * 60))
    }

    @Test func manualNeverRunsOnItsOwn() {
        #expect(BackupSchedule.manual.nextRun(after: .now) == nil)
    }
}

@Suite("OAuth")
struct OAuthTests {
    @Test func callbackSchemeIsReversedClientID() throws {
        let config = try #require(OAuthConfiguration(clientID: "1234-abcd.apps.googleusercontent.com"))
        #expect(config.callbackScheme == "com.googleusercontent.apps.1234-abcd")
        #expect(config.redirectURI == "com.googleusercontent.apps.1234-abcd:/oauth2redirect")
    }

    @Test func placeholderClientIDIsRejected() {
        #expect(OAuthConfiguration(clientID: "") == nil)
        #expect(OAuthConfiguration(clientID: "$(GOOGLE_CLIENT_ID)") == nil)
    }

    @Test func pkceChallengeIsURLSafe() {
        let pkce = PKCE()
        #expect(pkce.verifier.count >= 43)
        #expect(!pkce.challenge.contains("="))
        #expect(!pkce.challenge.contains("+"))
        #expect(!pkce.challenge.contains("/"))
    }
}
