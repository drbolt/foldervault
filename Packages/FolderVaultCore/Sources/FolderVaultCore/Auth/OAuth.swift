import CryptoKit
import Foundation

/// The Google OAuth client this app signs in with. It's an "iOS" type client from
/// Google Cloud Console (Google uses that type for macOS apps too), so there's no client secret.
public struct OAuthConfiguration: Sendable, Equatable {
    public let clientID: String

    /// Returns nil when the client ID is missing or still a placeholder.
    public init?(clientID: String) {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(".apps.googleusercontent.com"), !trimmed.contains("$(") else { return nil }
        self.clientID = trimmed
    }

    /// Google's redirect scheme for iOS-type clients is the client ID reversed:
    /// `123-abc.apps.googleusercontent.com` → `com.googleusercontent.apps.123-abc`.
    public var callbackScheme: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    public var redirectURI: String { "\(callbackScheme):/oauth2redirect" }

    /// Full Drive access, so the browser can show and reorganize everything in your Drive.
    public static let scopes = ["https://www.googleapis.com/auth/drive"]

    public static let authorizationEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    public static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    public static let revocationEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!
}

/// Proof Key for Code Exchange: a one-time secret that ties the sign-in page
/// to this app, so an intercepted redirect can't be used by anyone else.
public struct PKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String
    public let state: String

    public init() {
        verifier = Self.randomURLSafeString(byteCount: 32)
        challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
        state = Self.randomURLSafeString(byteCount: 16)
    }

    static func randomURLSafeString(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64URLEncodedString()
    }
}

/// A sign-in attempt: the page to show and the secrets needed to finish it.
public struct AuthorizationRequest: Sendable {
    public let url: URL
    public let pkce: PKCE
}

/// The tokens Google returns after sign-in.
public struct TokenSet: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    /// Treat the token as expired a minute early so a request never starts with one that's about to lapse.
    public func isValid(at date: Date = .now) -> Bool {
        expiresAt.timeIntervalSince(date) > 60
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
