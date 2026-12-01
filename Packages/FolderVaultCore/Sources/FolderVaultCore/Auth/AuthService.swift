import Foundation

/// Supplies a current access token for Drive requests.
public protocol AccessTokenProviding: Sendable {
    func accessToken() async throws -> String
    /// Gets a fresh token even if the saved one looks valid (used after a 401).
    func refreshAccessToken() async throws -> String
}

public enum SignInError: Error, LocalizedError, Sendable, Equatable {
    case stateMismatch
    case missingCode
    case denied(String)
    case tokenExchangeFailed(String)
    case noRefreshToken

    public var errorDescription: String? {
        switch self {
        case .stateMismatch: "The sign-in response didn't match this request. Please try again."
        case .missingCode: "Google didn't return a sign-in code."
        case .denied(let reason): reason == "access_denied" ? "Sign-in was cancelled." : "Google refused the sign-in (\(reason))."
        case .tokenExchangeFailed(let message): "Couldn't finish signing in: \(message)"
        case .noRefreshToken: "Google didn't grant offline access. Remove FolderVault from your Google account's third-party access and try again."
        }
    }
}

/// Signs in with Google (authorization code + PKCE), keeps the tokens in storage,
/// and refreshes the access token when it expires. Concurrent callers share one refresh.
public actor AuthService: AccessTokenProviding {
    public let configuration: OAuthConfiguration
    private let storage: any TokenStorage
    private let transport: any HTTPTransport
    private var tokens: TokenSet?
    private var loaded = false
    private var refreshTask: Task<TokenSet, any Error>?
    private var sessionGeneration: UInt64 = 0

    public init(configuration: OAuthConfiguration, storage: any TokenStorage, transport: any HTTPTransport = URLSessionTransport()) {
        self.configuration = configuration
        self.storage = storage
        self.transport = transport
    }

    private func currentTokens() -> TokenSet? {
        if !loaded {
            tokens = try? storage.load()
            loaded = true
        }
        return tokens
    }

    public var hasSavedSignIn: Bool { currentTokens() != nil }

    // MARK: Sign-in

    public func makeAuthorizationRequest() -> AuthorizationRequest {
        let pkce = PKCE()
        var components = URLComponents(url: OAuthConfiguration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: OAuthConfiguration.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
            // Always show the consent screen so Google returns a refresh token.
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "access_type", value: "offline"),
        ]
        return AuthorizationRequest(url: components.url!, pkce: pkce)
    }

    /// Finishes sign-in with the URL the sign-in sheet redirected to.
    public func completeSignIn(callbackURL: URL, request: AuthorizationRequest) async throws {
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") { throw SignInError.denied(error) }
        guard value("state") == request.pkce.state else { throw SignInError.stateMismatch }
        guard let code = value("code") else { throw SignInError.missingCode }

        let response = try await tokenRequest([
            "code": code,
            "client_id": configuration.clientID,
            "redirect_uri": configuration.redirectURI,
            "grant_type": "authorization_code",
            "code_verifier": request.pkce.verifier,
        ])
        guard let refreshToken = response.refresh_token else { throw SignInError.noRefreshToken }
        let newTokens = TokenSet(
            accessToken: response.access_token,
            refreshToken: refreshToken,
            expiresAt: Date.now.addingTimeInterval(TimeInterval(response.expires_in ?? 3600))
        )
        try storage.save(newTokens)
        sessionGeneration &+= 1
        tokens = newTokens
        loaded = true
    }

    /// Forgets the saved sign-in and asks Google to revoke it.
    public func signOut() async {
        let old = currentTokens()
        sessionGeneration &+= 1
        tokens = nil
        refreshTask?.cancel()
        refreshTask = nil
        try? storage.delete()
        if let old {
            var request = URLRequest(url: OAuthConfiguration.revocationEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            _ = try? await transport.send(request, body: .data(Self.formBody(["token": old.refreshToken])), progress: nil)
        }
    }

    // MARK: Tokens

    public func accessToken() async throws -> String {
        guard let tokens = currentTokens() else { throw DriveError.notSignedIn }
        if tokens.isValid() { return tokens.accessToken }
        return try await refreshAccessToken()
    }

    public func refreshAccessToken() async throws -> String {
        if let refreshTask { return try await refreshTask.value.accessToken }
        guard let current = currentTokens() else { throw DriveError.notSignedIn }
        let generation = sessionGeneration

        let task = Task { () throws -> TokenSet in
            let response = try await self.tokenRequest([
                "client_id": self.configuration.clientID,
                "refresh_token": current.refreshToken,
                "grant_type": "refresh_token",
            ])
            return TokenSet(
                accessToken: response.access_token,
                refreshToken: response.refresh_token ?? current.refreshToken,
                expiresAt: Date.now.addingTimeInterval(TimeInterval(response.expires_in ?? 3600))
            )
        }
        refreshTask = task
        defer { refreshTask = nil }

        do {
            let refreshed = try await task.value
            // Do not resurrect tokens if the user signed out (or signed in anew) while refreshing.
            guard sessionGeneration == generation else { throw DriveError.notSignedIn }
            tokens = refreshed
            try? storage.save(refreshed)
            return refreshed.accessToken
        } catch let error as DriveError where error == .reauthenticationRequired {
            if sessionGeneration == generation {
                tokens = nil
                try? storage.delete()
            }
            throw error
        }
    }

    // MARK: Token endpoint

    private struct TokenResponse: Decodable {
        var access_token: String
        var expires_in: Int?
        var refresh_token: String?
    }

    private struct TokenErrorResponse: Decodable {
        var error: String
        var error_description: String?
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: OAuthConfiguration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await transport.send(request, body: .data(Self.formBody(fields)), progress: nil)
        if (200..<300).contains(response.statusCode) {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        }
        let failure = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
        // invalid_grant: the refresh token was revoked or expired. The user must sign in again.
        if failure?.error == "invalid_grant", fields["grant_type"] == "refresh_token" {
            throw DriveError.reauthenticationRequired
        }
        if response.statusCode >= 500 {
            throw DriveError.http(status: response.statusCode, reason: failure?.error, message: failure?.error_description ?? "")
        }
        throw SignInError.tokenExchangeFailed(failure?.error_description ?? failure?.error ?? "HTTP \(response.statusCode)")
    }

    static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?")
        let body = fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        return Data(body.utf8)
    }
}
