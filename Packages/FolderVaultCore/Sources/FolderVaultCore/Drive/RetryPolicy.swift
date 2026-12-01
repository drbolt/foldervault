import Foundation

/// How long to wait before retrying a failed request: doubling each time (1 s, 2 s, 4 s…),
/// up to a cap, with a little random jitter so parallel uploads don't retry in lockstep.
public struct RetryPolicy: Sendable {
    public var maxRetries: Int
    public var baseDelay: Duration
    public var maxDelay: Duration

    public init(maxRetries: Int, baseDelay: Duration, maxDelay: Duration) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    public static let standard = RetryPolicy(maxRetries: 6, baseDelay: .seconds(1), maxDelay: .seconds(32))
    /// For tests: retries right away.
    public static let immediate = RetryPolicy(maxRetries: 3, baseDelay: .zero, maxDelay: .zero)

    public func delay(forRetry retry: Int) -> Duration {
        guard baseDelay > .zero else { return .zero }
        let exponential = baseDelay * Int(pow(2.0, Double(max(retry - 1, 0))))
        let capped = min(exponential, maxDelay)
        return capped + .milliseconds(Int.random(in: 0...1000))
    }

    /// Network failures that usually clear up on their own.
    public static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed,
             .badServerResponse, .resourceUnavailable:
            true
        default:
            false
        }
    }
}
