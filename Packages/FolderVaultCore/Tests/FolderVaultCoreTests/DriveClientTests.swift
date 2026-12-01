import Foundation
import Synchronization
import Testing
@testable import FolderVaultCore

/// Records requests and replies from a script.
final class ScriptedTransport: HTTPTransport {
    struct Reply: Sendable {
        var status: Int
        var body: String = ""
        var headers: [String: String] = [:]
    }

    struct Sent: Sendable {
        var request: URLRequest
        var body: Data?
    }

    private let state: Mutex<(replies: [Reply], sent: [Sent])>
    private let fallback: (@Sendable (URLRequest) -> Reply)?

    init(_ replies: [Reply], fallback: (@Sendable (URLRequest) -> Reply)? = nil) {
        state = Mutex((replies, []))
        self.fallback = fallback
    }

    var sent: [Sent] { state.withLock { $0.sent } }

    private func next(for request: URLRequest, body: Data?) -> Reply {
        state.withLock { state in
            state.sent.append(Sent(request: request, body: body))
            if !state.replies.isEmpty { return state.replies.removeFirst() }
            return fallback?(request) ?? Reply(status: 500)
        }
    }

    private func response(_ reply: Reply, for request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
    }

    func send(_ request: URLRequest, body: HTTPBody, progress: ByteProgress?) async throws -> (Data, HTTPURLResponse) {
        let data: Data? = switch body {
        case .none: nil
        case .data(let data): data
        case .file(let url): try Data(contentsOf: url)
        }
        let reply = next(for: request, body: data)
        progress?(Int64(data?.count ?? 0))
        return (Data(reply.body.utf8), response(reply, for: request))
    }

    func download(_ request: URLRequest, progress: ByteProgress?) async throws -> (URL, HTTPURLResponse) {
        let reply = next(for: request, body: nil)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(reply.body.utf8).write(to: url)
        return (url, response(reply, for: request))
    }
}

/// Hands out "token1", then "token2" after a refresh.
actor CountingTokens: AccessTokenProviding {
    var refreshes = 0
    func accessToken() -> String { "token\(refreshes + 1)" }
    func refreshAccessToken() -> String {
        refreshes += 1
        return "token\(refreshes + 1)"
    }
}

@Suite("Drive client")
struct DriveClientTests {
    let tokens = CountingTokens()

    func client(_ transport: ScriptedTransport) -> DriveClient {
        DriveClient(tokens: tokens, transport: transport, retry: .immediate)
    }

    func query(_ sent: ScriptedTransport.Sent) -> [String: String] {
        let items = URLComponents(url: sent.request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func listingFollowsPagesAndEscapesQuotes() async throws {
        let transport = ScriptedTransport([
            .init(status: 200, body: #"{"nextPageToken":"p2","files":[{"id":"1","name":"One","mimeType":"text/plain","size":"42","modifiedTime":"2026-01-02T03:04:05.678Z"}]}"#),
            .init(status: 200, body: #"{"files":[{"id":"2","name":"Two","mimeType":"application/vnd.google-apps.folder"}]}"#),
        ])

        let files = try await client(transport).listFiles(query: "name = 'O\\'Brien'")

        #expect(files.map(\.id) == ["1", "2"])
        #expect(files[0].size == 42)
        #expect(files[0].modifiedTime == DriveJSON.parseDate("2026-01-02T03:04:05.678Z"))
        #expect(files[1].isFolder)
        #expect(query(transport.sent[0])["q"] == "name = 'O\\'Brien'")
        #expect(query(transport.sent[1])["pageToken"] == "p2")
        #expect(transport.sent[0].request.value(forHTTPHeaderField: "Authorization") == "Bearer token1")
    }

    @Test func escapeHandlesQuotesAndBackslashes() {
        #expect(DriveClient.escape(#"it's a\b"#) == #"it\'s a\\b"#)
    }

    @Test func expiredTokenIsRefreshedOnce() async throws {
        let transport = ScriptedTransport([
            .init(status: 401, body: #"{"error":{"code":401,"message":"Invalid Credentials"}}"#),
            .init(status: 200, body: #"{"id":"x","name":"X","mimeType":"text/plain"}"#),
        ])

        let file = try await client(transport).file(id: "x")

        #expect(file.name == "X")
        #expect(await tokens.refreshes == 1)
        #expect(transport.sent[1].request.value(forHTTPHeaderField: "Authorization") == "Bearer token2")
    }

    @Test func rateLimitIsRetried() async throws {
        let transport = ScriptedTransport([
            .init(status: 403, body: #"{"error":{"code":403,"message":"Rate Limit Exceeded","errors":[{"reason":"userRateLimitExceeded"}]}}"#),
            .init(status: 503),
            .init(status: 200, body: #"{"id":"x","name":"X","mimeType":"text/plain"}"#),
        ])

        _ = try await client(transport).file(id: "x")

        #expect(transport.sent.count == 3)
    }

    @Test func notFoundIsNotRetried() async throws {
        let transport = ScriptedTransport([.init(status: 404, body: #"{"error":{"code":404,"message":"File not found: x.","errors":[{"reason":"notFound"}]}}"#)])

        await #expect(throws: DriveError.http(status: 404, reason: "notFound", message: "File not found: x.")) {
            try await client(transport).file(id: "x")
        }
        #expect(transport.sent.count == 1)
    }

    @Test func moveSwapsParents() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: #"{"id":"f","name":"F","mimeType":"text/plain","parents":["new"]}"#)])

        _ = try await client(transport).move(fileID: "f", fromParents: ["old"], toParent: "new")

        let sent = transport.sent[0]
        #expect(sent.request.httpMethod == "PATCH")
        #expect(query(sent)["addParents"] == "new")
        #expect(query(sent)["removeParents"] == "old")
    }

    @Test func smallFileUsesMultipartUpload() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("note.txt", "hello")
        let transport = ScriptedTransport([.init(status: 200, body: #"{"id":"n","name":"note.txt","mimeType":"text/plain","md5Checksum":"5d41402abc4b2a76b9719d911017c592"}"#)])

        let file = try await client(transport).upload(
            fileAt: folder.url.appending(path: "note.txt"), name: "note.txt", parentID: "p",
            replacing: nil, modifiedTime: Date(timeIntervalSince1970: 0), appProperties: [:], progress: nil
        )

        #expect(file.id == "n")
        let sent = transport.sent[0]
        #expect(query(sent)["uploadType"] == "multipart")
        #expect(sent.request.httpMethod == "POST")
        let body = String(decoding: sent.body ?? Data(), as: UTF8.self)
        #expect(body.contains(#""parents":["p"]"#))
        #expect(body.contains("1970-01-01T00:00:00.000Z"))
        #expect(body.contains("hello"))
    }

    @Test func replacingAFileSendsPatchWithoutParents() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        try folder.write("note.txt", "v2")
        let transport = ScriptedTransport([.init(status: 200, body: #"{"id":"n","name":"note.txt","mimeType":"text/plain"}"#)])

        _ = try await client(transport).upload(
            fileAt: folder.url.appending(path: "note.txt"), name: "note.txt", parentID: "p",
            replacing: "n", modifiedTime: nil, appProperties: [:], progress: nil
        )

        let sent = transport.sent[0]
        #expect(sent.request.httpMethod == "PATCH")
        #expect(sent.request.url!.path().hasSuffix("/files/n"))
        #expect(!String(decoding: sent.body ?? Data(), as: UTF8.self).contains("parents"))
    }

    @Test func largeFileUploadsInChunksAndResumesAfterAnError() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "big.bin")
        let chunk = DriveClient.chunkSize
        let size = Int(chunk) * 2 + 1_000_000
        try Data(repeating: 7, count: size).write(to: url)
        let transport = ScriptedTransport([
            .init(status: 200, headers: ["Location": "https://upload.example/session1"]),   // start session
            .init(status: 308, headers: ["Range": "bytes=0-\(chunk - 1)"]),                // chunk 1 accepted
            .init(status: 503),                                                              // chunk 2 fails
            .init(status: 308, headers: ["Range": "bytes=0-\(chunk + chunk / 2 - 1)"]),    // status: half of chunk 2 arrived
            .init(status: 200, body: #"{"id":"big","name":"big.bin","mimeType":"application/octet-stream"}"#),
        ])
        let progress = Mutex<Int64>(0)

        let file = try await client(transport).upload(
            fileAt: url, name: "big.bin", parentID: "p", replacing: nil, modifiedTime: nil, appProperties: [:],
            progress: { bytes in progress.withLock { $0 = bytes } }
        )

        #expect(file.id == "big")
        let ranges = transport.sent.map { $0.request.value(forHTTPHeaderField: "Content-Range") }
        #expect(query(transport.sent[0])["uploadType"] == "resumable")
        #expect(transport.sent[0].request.value(forHTTPHeaderField: "X-Upload-Content-Length") == String(size))
        #expect(ranges == [
            nil,
            "bytes 0-\(chunk - 1)/\(size)",
            "bytes \(chunk)-\(chunk * 2 - 1)/\(size)",
            "bytes */\(size)",
            "bytes \(chunk + chunk / 2)-\(size - 1)/\(size)",   // resend from there to the end
        ])
        #expect(progress.withLock { $0 } == Int64(size))
    }

    @Test func googleDocsDownloadAsOfficeFiles() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        let doc = DriveFile(id: "d", name: "Plan", mimeType: "application/vnd.google-apps.document")
        #expect(doc.localFileName == "Plan.docx")
        let transport = ScriptedTransport([.init(status: 200, body: "docx bytes")])

        let destination = folder.url.appending(path: doc.localFileName)
        try await client(transport).download(doc, to: destination)

        #expect(transport.sent[0].request.url!.path().hasSuffix("/files/d/export"))
        #expect(try String(contentsOf: destination, encoding: .utf8) == "docx bytes")
    }

    @Test func refreshTokenRevokedRequiresSignIn() async throws {
        let transport = ScriptedTransport([.init(status: 400, body: #"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#)])
        let storage = InMemoryTokenStorage(TokenSet(accessToken: "old", refreshToken: "r", expiresAt: .distantPast))
        let auth = AuthService(configuration: OAuthConfiguration(clientID: "1-a.apps.googleusercontent.com")!, storage: storage, transport: transport)

        await #expect(throws: DriveError.reauthenticationRequired) {
            try await auth.accessToken()
        }
        #expect(try storage.load() == nil)
    }

    @Test func localFileNameSanitizesSlashesAndTraversal() {
        let slashed = DriveFile(id: "1", name: "Q1/Q2:Report.pdf", mimeType: "application/pdf")
        #expect(slashed.localFileName == "Q1-Q2-Report.pdf")

        let traversal = DriveFile(id: "2", name: "..", mimeType: "text/plain")
        #expect(traversal.localFileName == "Untitled")
        #expect(traversal.safeLocalName == "Untitled")

        let doc = DriveFile(id: "3", name: "2026/2027 Plan", mimeType: "application/vnd.google-apps.document")
        #expect(doc.localFileName == "2026-2027 Plan.docx")

        let folderShortcut = DriveFile(
            id: "4", name: "Shared Docs", mimeType: DriveMimeType.shortcut,
            shortcutDetails: .init(targetId: "t1", targetMimeType: DriveMimeType.folder)
        )
        #expect(folderShortcut.isDownloadable)
        #expect(folderShortcut.browsableFolderID == "t1")
    }

    @Test func listFilesCapsPageSizeAndResultCountToLimit() async throws {
        let transport = ScriptedTransport([
            .init(status: 200, body: #"{"nextPageToken":"p2","files":[{"id":"1","name":"One","mimeType":"text/plain"},{"id":"2","name":"Two","mimeType":"text/plain"}]}"#),
        ])

        let files = try await client(transport).listFiles(query: "trashed = false", limit: 1)

        #expect(files.map(\.id) == ["1"])
        #expect(query(transport.sent[0])["pageSize"] == "1")
        #expect(transport.sent.count == 1)
    }

    @Test func resumableUploadRetriesTransientUploadStatusFailure() async throws {
        let folder = try TempFolder()
        defer { folder.cleanUp() }
        let url = folder.url.appending(path: "big.bin")
        let chunk = DriveClient.chunkSize
        let size = Int(chunk) + 512_000
        try Data(repeating: 3, count: size).write(to: url)
        let transport = ScriptedTransport([
            .init(status: 200, headers: ["Location": "https://upload.example/session2"]),
            .init(status: 503),                                              // chunk 1 fails
            .init(status: 503),                                              // uploadStatus fails transiently
            .init(status: 308, headers: ["Range": "bytes=0-\(chunk - 1)"]),  // uploadStatus succeeds
            .init(status: 200, body: #"{"id":"big2","name":"big.bin","mimeType":"application/octet-stream"}"#),
        ])

        let file = try await client(transport).upload(
            fileAt: url, name: "big.bin", parentID: "p", replacing: nil, modifiedTime: nil, appProperties: [:], progress: nil
        )
        #expect(file.id == "big2")
    }
}
