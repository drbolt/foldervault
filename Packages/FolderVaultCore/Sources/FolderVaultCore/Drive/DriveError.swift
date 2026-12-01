import Foundation

public enum DriveError: Error, LocalizedError, Sendable, Equatable {
    /// No Google account is signed in.
    case notSignedIn
    /// Google rejected the saved sign-in (revoked, expired, or the password changed). Sign in again.
    case reauthenticationRequired
    /// Drive answered with an error status.
    case http(status: Int, reason: String?, message: String)
    case invalidResponse
    /// A resumable upload ended without Drive confirming the file.
    case uploadIncomplete
    /// The uploaded bytes don't match the file on the Mac.
    case checksumMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn:
            "You're not signed in to Google Drive."
        case .reauthenticationRequired:
            "Google needs you to sign in again."
        case .http(let status, let reason, let message):
            if reason == "storageQuotaExceeded" { "Your Google Drive storage is full." }
            else if message.isEmpty { "Google Drive returned error \(status)." }
            else { message }
        case .invalidResponse:
            "Google Drive sent a response the app didn't understand."
        case .uploadIncomplete:
            "The upload didn't finish. It will be retried."
        case .checksumMismatch(let name):
            "“\(name)” changed or was corrupted while uploading. It will be uploaded again next time."
        }
    }

    public var status: Int? {
        if case .http(let status, _, _) = self { return status }
        return nil
    }

    public var reason: String? {
        if case .http(_, let reason, _) = self { return reason }
        return nil
    }

    public var isNotFound: Bool { status == 404 }

    /// Worth trying again after a pause: rate limits and server-side hiccups.
    public var isRetryable: Bool {
        switch status {
        case 408, 429, 500, 502, 503, 504: true
        case 403: ["rateLimitExceeded", "userRateLimitExceeded"].contains(reason ?? "")
        default: false
        }
    }

    /// Errors that will fail every remaining file too, so a backup should stop.
    public var stopsBackup: Bool {
        switch self {
        case .notSignedIn, .reauthenticationRequired: true
        case .http(_, let reason, _): reason == "storageQuotaExceeded"
        default: false
        }
    }

    /// Builds an error from Drive's JSON error body:
    /// `{"error": {"code": 404, "message": "...", "errors": [{"reason": "notFound"}]}}`.
    static func from(status: Int, data: Data) -> DriveError {
        struct Envelope: Decodable {
            struct Body: Decodable {
                struct Item: Decodable { var reason: String? }
                var message: String?
                var errors: [Item]?
                var status: String?
            }
            var error: Body?
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        let message = envelope?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        let reason = envelope?.error?.errors?.first?.reason ?? envelope?.error?.status
        return .http(status: status, reason: reason, message: message)
    }
}
