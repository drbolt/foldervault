import Foundation

/// What a request sends as its body.
public enum HTTPBody: Sendable {
    case none
    case data(Data)
    case file(URL)
}

/// Reports how many bytes of a request or download have moved so far.
public typealias ByteProgress = @Sendable (Int64) -> Void

/// The network layer the Drive client and sign-in code talk to.
/// The app uses `URLSessionTransport`; tests swap in a fake.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, body: HTTPBody, progress: ByteProgress?) async throws -> (Data, HTTPURLResponse)
    /// Downloads the response body to a temporary file the caller must move or delete.
    func download(_ request: URLRequest, progress: ByteProgress?) async throws -> (URL, HTTPURLResponse)
}

public final class URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 120
            configuration.waitsForConnectivity = true
            configuration.httpMaximumConnectionsPerHost = 8
            self.session = URLSession(configuration: configuration)
        }
    }

    public func send(_ request: URLRequest, body: HTTPBody, progress: ByteProgress?) async throws -> (Data, HTTPURLResponse) {
        let delegate = progress.map { ProgressTaskDelegate(direction: .sending, handler: $0) }
        let result: (Data, URLResponse)
        switch body {
        case .none:
            result = try await session.data(for: request, delegate: delegate)
        case .data(let data):
            result = try await session.upload(for: request, from: data, delegate: delegate)
        case .file(let url):
            result = try await session.upload(for: request, fromFile: url, delegate: delegate)
        }
        guard let http = result.1 as? HTTPURLResponse else { throw DriveError.invalidResponse }
        return (result.0, http)
    }

    public func download(_ request: URLRequest, progress: ByteProgress?) async throws -> (URL, HTTPURLResponse) {
        let delegate = progress.map { ProgressTaskDelegate(direction: .receiving, handler: $0) }
        let (url, response) = try await session.download(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else { throw DriveError.invalidResponse }
        return (url, http)
    }
}

/// Polls a task's byte counters four times a second. Polling works the same for
/// uploads and downloads, and keeps progress updates from flooding the UI.
private final class ProgressTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    enum Direction: Sendable { case sending, receiving }

    let direction: Direction
    let handler: ByteProgress

    init(direction: Direction, handler: @escaping ByteProgress) {
        self.direction = direction
        self.handler = handler
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let direction = direction
        let handler = handler
        Task {
            var last: Int64 = -1
            while task.state == .running || task.state == .suspended {
                let bytes = direction == .sending ? task.countOfBytesSent : task.countOfBytesReceived
                if bytes != last {
                    handler(bytes)
                    last = bytes
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            let final = direction == .sending ? task.countOfBytesSent : task.countOfBytesReceived
            if final != last { handler(final) }
        }
    }
}
