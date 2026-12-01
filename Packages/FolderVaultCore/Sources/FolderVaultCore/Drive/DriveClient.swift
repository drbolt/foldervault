import Foundation

/// The Drive operations the backup engine needs. `DriveClient` is the real one; tests use a fake.
public protocol DriveAPI: Sendable {
    func file(id: String) async throws -> DriveFile
    func children(ofFolder folderID: String) async throws -> [DriveFile]
    func createFolder(name: String, parentID: String, appProperties: [String: String]) async throws -> DriveFile
    /// Uploads a new file into `parentID`, or a new version of `replacing` when given.
    func upload(
        fileAt url: URL,
        name: String,
        parentID: String?,
        replacing fileID: String?,
        modifiedTime: Date?,
        appProperties: [String: String],
        progress: ByteProgress?
    ) async throws -> DriveFile
    func trash(fileID: String) async throws
}

/// A thin client for the Google Drive REST API v3.
public final class DriveClient: DriveAPI {
    public static let apiBase = URL(string: "https://www.googleapis.com/drive/v3/")!
    public static let uploadBase = URL(string: "https://www.googleapis.com/upload/drive/v3/")!
    /// Files at or under this size go up in one request; bigger ones use a resumable upload.
    public static let simpleUploadLimit: Int64 = 5 * 1024 * 1024
    /// Resumable chunk size. Drive requires a multiple of 256 KiB.
    public static let chunkSize: Int64 = 8 * 1024 * 1024

    private let tokens: any AccessTokenProviding
    private let transport: any HTTPTransport
    private let retry: RetryPolicy
    private let resumeStore: ResumableUploadStore?

    public init(
        tokens: any AccessTokenProviding,
        transport: any HTTPTransport = URLSessionTransport(),
        retry: RetryPolicy = .standard,
        resumeStore: ResumableUploadStore? = nil
    ) {
        self.tokens = tokens
        self.transport = transport
        self.retry = retry
        self.resumeStore = resumeStore
    }

    // MARK: Reading

    public func about() async throws -> DriveAbout {
        let url = Self.url(Self.apiBase, "about", ["fields": "user(displayName,emailAddress,photoLink),storageQuota"])
        return try await decode(DriveAbout.self, from: request(url))
    }

    public func file(id: String) async throws -> DriveFile {
        let url = Self.url(Self.apiBase, "files/\(id)", ["fields": DriveFile.fields, "supportsAllDrives": "true"])
        return try await decode(DriveFile.self, from: request(url))
    }

    public func children(ofFolder folderID: String) async throws -> [DriveFile] {
        try await listFiles(query: "'\(Self.escape(folderID))' in parents and trashed = false")
    }

    public func sharedWithMe() async throws -> [DriveFile] {
        try await listFiles(query: "sharedWithMe = true and trashed = false", orderBy: "sharedWithMeTime desc")
    }

    /// Searches file names across the whole Drive.
    public func search(name: String) async throws -> [DriveFile] {
        try await listFiles(query: "name contains '\(Self.escape(name))' and trashed = false", orderBy: "folder,modifiedTime desc", limit: 500)
    }

    /// Runs a `files.list` query and follows every page.
    public func listFiles(query: String, orderBy: String? = "folder,name_natural", limit: Int? = nil) async throws -> [DriveFile] {
        var results: [DriveFile] = []
        var pageToken: String?
        repeat {
            let remaining = limit.map { max($0 - results.count, 1) } ?? 1000
            var parameters = [
                "q": query,
                "fields": "nextPageToken,files(\(DriveFile.fields))",
                "pageSize": String(min(remaining, 1000)),
                "spaces": "drive",
                "supportsAllDrives": "true",
                "includeItemsFromAllDrives": "true",
            ]
            if let orderBy { parameters["orderBy"] = orderBy }
            if let pageToken { parameters["pageToken"] = pageToken }
            let page = try await decode(DriveFileList.self, from: request(Self.url(Self.apiBase, "files", parameters)))
            results += page.files
            pageToken = page.nextPageToken
            if let limit, results.count >= limit {
                return Array(results.prefix(limit))
            }
        } while pageToken != nil
        return results
    }

    // MARK: Changing

    public func createFolder(name: String, parentID: String, appProperties: [String: String] = [:]) async throws -> DriveFile {
        var metadata: [String: Any] = ["name": name, "mimeType": DriveMimeType.folder, "parents": [parentID]]
        if !appProperties.isEmpty { metadata["appProperties"] = appProperties }
        let url = Self.url(Self.apiBase, "files", ["fields": DriveFile.fields, "supportsAllDrives": "true"])
        return try await decode(DriveFile.self, from: request(url, method: "POST", json: metadata))
    }

    public func rename(fileID: String, to name: String) async throws -> DriveFile {
        let url = Self.url(Self.apiBase, "files/\(fileID)", ["fields": DriveFile.fields, "supportsAllDrives": "true"])
        return try await decode(DriveFile.self, from: request(url, method: "PATCH", json: ["name": name]))
    }

    /// Moves an item by swapping its parent folder (a Drive item has one parent).
    public func move(fileID: String, fromParents: [String], toParent: String) async throws -> DriveFile {
        var parameters = ["fields": DriveFile.fields, "supportsAllDrives": "true", "addParents": toParent]
        let remove = fromParents.filter { $0 != toParent }
        if !remove.isEmpty { parameters["removeParents"] = remove.joined(separator: ",") }
        let url = Self.url(Self.apiBase, "files/\(fileID)", parameters)
        return try await decode(DriveFile.self, from: request(url, method: "PATCH", json: [:]))
    }

    /// Moves an item to Drive's trash, where it stays recoverable for 30 days.
    public func trash(fileID: String) async throws {
        let url = Self.url(Self.apiBase, "files/\(fileID)", ["fields": "id", "supportsAllDrives": "true"])
        _ = try await request(url, method: "PATCH", json: ["trashed": true])
    }

    /// Finds a folder under `parentID` tagged with the given app property, or creates it.
    public func ensureFolder(named name: String, in parentID: String, taggedWith tag: (key: String, value: String)) async throws -> DriveFile {
        let query = """
        '\(Self.escape(parentID))' in parents and trashed = false and mimeType = '\(DriveMimeType.folder)' \
        and appProperties has { key='\(Self.escape(tag.key))' and value='\(Self.escape(tag.value))' }
        """
        if let existing = try await listFiles(query: query, orderBy: nil, limit: 1).first { return existing }
        return try await createFolder(name: name, parentID: parentID, appProperties: [tag.key: tag.value])
    }

    // MARK: Uploading

    public func upload(
        fileAt url: URL,
        name: String,
        parentID: String?,
        replacing fileID: String?,
        modifiedTime: Date?,
        appProperties: [String: String] = [:],
        progress: ByteProgress? = nil
    ) async throws -> DriveFile {
        let size = try Self.fileSize(of: url)
        var metadata: [String: Any] = ["name": name]
        if fileID == nil, let parentID { metadata["parents"] = [parentID] }
        if let modifiedTime { metadata["modifiedTime"] = DriveJSON.formatDate(modifiedTime) }
        if !appProperties.isEmpty { metadata["appProperties"] = appProperties }
        let mimeType = DriveMimeType.forUpload(url)

        if size <= Self.simpleUploadLimit {
            return try await multipartUpload(url: url, metadata: metadata, mimeType: mimeType, replacing: fileID, progress: progress)
        }
        return try await resumableUpload(url: url, size: size, metadata: metadata, mimeType: mimeType, replacing: fileID, parentID: parentID, progress: progress)
    }

    private func multipartUpload(url: URL, metadata: [String: Any], mimeType: String, replacing fileID: String?, progress: ByteProgress?) async throws -> DriveFile {
        let boundary = "FolderVault-\(UUID().uuidString)"
        let content = try Data(contentsOf: url, options: .mappedIfSafe)
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(try JSONSerialization.data(withJSONObject: metadata))
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(content)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let path = fileID.map { "files/\($0)" } ?? "files"
        let endpoint = Self.url(Self.uploadBase, path, ["uploadType": "multipart", "fields": DriveFile.fields, "supportsAllDrives": "true"])
        let data = try await request(
            endpoint,
            method: fileID == nil ? "POST" : "PATCH",
            headers: ["Content-Type": "multipart/related; boundary=\(boundary)"],
            body: .data(body),
            progress: Self.offsetProgress(progress, base: 0, cap: Int64(content.count))
        )
        return try decode(DriveFile.self, from: data)
    }

    private func resumableUpload(
        url: URL,
        size: Int64,
        metadata: [String: Any],
        mimeType: String,
        replacing fileID: String?,
        parentID: String?,
        progress: ByteProgress?
    ) async throws -> DriveFile {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let resumeKey = ResumableUploadStore.key(path: url.path, size: size, modified: modified, target: fileID ?? parentID ?? "")

        // Pick up an upload interrupted earlier (even in a previous launch) if Google still has it.
        var sessionURL: URL?
        var offset: Int64 = 0
        if let saved = await resumeStore?.session(for: resumeKey) {
            switch try? await uploadStatus(sessionURL: saved, size: size) {
            case .complete(let file)?:
                await resumeStore?.remove(resumeKey)
                progress?(size)
                return file
            case .incomplete(let received)?:
                sessionURL = saved
                offset = received
                progress?(received)
            case nil:
                await resumeStore?.remove(resumeKey)
            }
        }

        if sessionURL == nil {
            sessionURL = try await startResumableSession(metadata: metadata, mimeType: mimeType, size: size, replacing: fileID)
            await resumeStore?.save(sessionURL!, for: resumeKey)
        }
        guard let sessionURL else { throw DriveError.uploadIncomplete }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var failures = 0
        while true {
            try Task.checkCancellation()
            guard offset < size else {
                // Google has every byte but hasn't confirmed the file yet. Ask once more.
                if case .complete(let file) = try await uploadStatus(sessionURL: sessionURL, size: size) {
                    await resumeStore?.remove(resumeKey)
                    progress?(size)
                    return file
                }
                throw DriveError.uploadIncomplete
            }
            let length = min(Self.chunkSize, size - offset)
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: Int(length)) ?? Data()
            guard chunk.count == Int(length), !chunk.isEmpty else {
                // The file shrunk or changed while uploading.
                await resumeStore?.remove(resumeKey)
                throw DriveError.checksumMismatch(url.lastPathComponent)
            }
            var chunkRequest = URLRequest(url: sessionURL)
            chunkRequest.httpMethod = "PUT"
            chunkRequest.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
            chunkRequest.setValue("bytes \(offset)-\(offset + Int64(chunk.count) - 1)/\(size)", forHTTPHeaderField: "Content-Range")

            let base = offset
            do {
                let (data, response) = try await transport.send(
                    chunkRequest,
                    body: .data(chunk),
                    progress: Self.offsetProgress(progress, base: base, cap: Int64(chunk.count))
                )
                switch response.statusCode {
                case 200, 201:
                    await resumeStore?.remove(resumeKey)
                    progress?(size)
                    return try decode(DriveFile.self, from: data)
                case 308:
                    offset = Self.receivedBytes(from: response) ?? (base + Int64(chunk.count))
                    failures = 0
                    continue
                case 404, 410:
                    // The session expired. Start over next time.
                    await resumeStore?.remove(resumeKey)
                    throw DriveError.from(status: response.statusCode, data: data)
                default:
                    let error = DriveError.from(status: response.statusCode, data: data)
                    guard error.isRetryable else { throw error }
                }
            } catch let error as URLError where RetryPolicy.isTransient(error) {
                // Fall through to ask Google how much it received.
            }

            // Retry checking upload status if the connection is still recovering.
            while true {
                failures += 1
                guard failures <= retry.maxRetries else { throw DriveError.uploadIncomplete }
                try await Task.sleep(for: retry.delay(forRetry: failures))
                do {
                    switch try await uploadStatus(sessionURL: sessionURL, size: size) {
                    case .complete(let file):
                        await resumeStore?.remove(resumeKey)
                        progress?(size)
                        return file
                    case .incomplete(let received):
                        offset = received
                        progress?(received)
                    }
                    break
                } catch let error as DriveError where error.status == 404 || error.status == 410 {
                    await resumeStore?.remove(resumeKey)
                    throw error
                } catch let error as DriveError where error.isRetryable {
                    continue
                } catch let error as URLError where RetryPolicy.isTransient(error) {
                    continue
                }
            }
        }
    }

    private func startResumableSession(metadata: [String: Any], mimeType: String, size: Int64, replacing fileID: String?) async throws -> URL {
        let path = fileID.map { "files/\($0)" } ?? "files"
        let endpoint = Self.url(Self.uploadBase, path, ["uploadType": "resumable", "fields": DriveFile.fields, "supportsAllDrives": "true"])
        let body = try JSONSerialization.data(withJSONObject: metadata)
        let (_, response) = try await requestWithResponse(
            endpoint,
            method: fileID == nil ? "POST" : "PATCH",
            headers: [
                "Content-Type": "application/json; charset=UTF-8",
                "X-Upload-Content-Type": mimeType,
                "X-Upload-Content-Length": String(size),
            ],
            body: .data(body)
        )
        guard let location = response.value(forHTTPHeaderField: "Location"), let sessionURL = URL(string: location) else {
            throw DriveError.invalidResponse
        }
        return sessionURL
    }

    private enum UploadStatus {
        case complete(DriveFile)
        case incomplete(received: Int64)
    }

    /// Asks Google how many bytes of a resumable upload it has.
    private func uploadStatus(sessionURL: URL, size: Int64) async throws -> UploadStatus {
        var statusRequest = URLRequest(url: sessionURL)
        statusRequest.httpMethod = "PUT"
        statusRequest.setValue("0", forHTTPHeaderField: "Content-Length")
        statusRequest.setValue("bytes */\(size)", forHTTPHeaderField: "Content-Range")
        let (data, response) = try await transport.send(statusRequest, body: .none, progress: nil)
        switch response.statusCode {
        case 200, 201: return .complete(try decode(DriveFile.self, from: data))
        case 308: return .incomplete(received: Self.receivedBytes(from: response) ?? 0)
        default: throw DriveError.from(status: response.statusCode, data: data)
        }
    }

    /// Turns "bytes sent in this request" into "bytes sent of the whole file".
    static func offsetProgress(_ progress: ByteProgress?, base: Int64, cap: Int64) -> ByteProgress? {
        guard let progress else { return nil }
        return { @Sendable sent in progress(base + min(sent, cap)) }
    }

    /// Reads `Range: bytes=0-12345` → 12346 bytes received.
    static func receivedBytes(from response: HTTPURLResponse) -> Int64? {
        guard let range = response.value(forHTTPHeaderField: "Range"),
              let last = range.split(separator: "-").last,
              let end = Int64(last) else { return nil }
        return end + 1
    }

    // MARK: Downloading

    /// Downloads a file's contents (or an exported copy of a Google file) to `destination`.
    public func download(_ file: DriveFile, to destination: URL, progress: ByteProgress? = nil) async throws {
        let endpoint: URL
        if let format = file.exportFormat {
            endpoint = Self.url(Self.apiBase, "files/\(file.id)/export", ["mimeType": format.mimeType])
        } else {
            endpoint = Self.url(Self.apiBase, "files/\(file.id)", ["alt": "media", "supportsAllDrives": "true", "acknowledgeAbuse": "false"])
        }
        let temporary = try await withRetries { token in
            var request = URLRequest(url: endpoint)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (location, response) = try await self.transport.download(request, progress: progress)
            guard (200..<300).contains(response.statusCode) else {
                let data = (try? Data(contentsOf: location)) ?? Data()
                try? FileManager.default.removeItem(at: location)
                throw DriveError.from(status: response.statusCode, data: data)
            }
            return location
        }
        var moved = false
        defer { if !moved { try? FileManager.default.removeItem(at: temporary) } }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        moved = true
    }

    // MARK: Plumbing

    private func request(
        _ url: URL,
        method: String = "GET",
        json: [String: Any]? = nil,
        headers: [String: String] = [:],
        body: HTTPBody = .none,
        progress: ByteProgress? = nil
    ) async throws -> Data {
        try await requestWithResponse(url, method: method, json: json, headers: headers, body: body, progress: progress).0
    }

    private func requestWithResponse(
        _ url: URL,
        method: String = "GET",
        json: [String: Any]? = nil,
        headers: [String: String] = [:],
        body: HTTPBody = .none,
        progress: ByteProgress? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var headers = headers
        var body = body
        if let json {
            body = .data(try JSONSerialization.data(withJSONObject: json))
            headers["Content-Type"] = "application/json; charset=UTF-8"
        }
        let finalBody = body
        let finalHeaders = headers
        return try await withRetries { token in
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            for (field, value) in finalHeaders { request.setValue(value, forHTTPHeaderField: field) }
            let (data, response) = try await self.transport.send(request, body: finalBody, progress: progress)
            guard (200..<300).contains(response.statusCode) else {
                throw DriveError.from(status: response.statusCode, data: data)
            }
            return (data, response)
        }
    }

    /// Runs a request, refreshing the token once on a 401 and backing off on rate limits and server errors.
    private func withRetries<T: Sendable>(_ operation: @Sendable (String) async throws -> T) async throws -> T {
        var retries = 0
        var refreshed = false
        while true {
            let token = try await tokens.accessToken()
            do {
                return try await operation(token)
            } catch let error as DriveError {
                if error.status == 401, !refreshed {
                    refreshed = true
                    _ = try await tokens.refreshAccessToken()
                    continue
                }
                guard error.isRetryable, retries < retry.maxRetries else { throw error }
            } catch let error as URLError {
                guard RetryPolicy.isTransient(error), retries < retry.maxRetries else { throw error }
            }
            retries += 1
            try await Task.sleep(for: retry.delay(forRetry: retries))
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try DriveJSON.decoder().decode(type, from: data)
        } catch {
            throw DriveError.invalidResponse
        }
    }

    public static func fileSize(of url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    /// Escapes a value for use inside single quotes in a Drive query.
    public static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    static func url(_ base: URL, _ path: String, _ parameters: [String: String]) -> URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?/")
        let query = parameters
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = query
        return components.url!
    }
}
