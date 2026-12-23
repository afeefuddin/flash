import Foundation

enum Response: Equatable, Sendable {
    case time(Duration)
    case timedOut
    /// Something is listening, but it does not speak HTTP.
    case notHTTP
}

/// Times how long a local server takes to answer a request for its root page.
final class ResponseProbe: NSObject, URLSessionTaskDelegate, Sendable {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    func measure(port: Int) async -> Response {
        var request = URLRequest(url: URL(string: "http://localhost:\(port)/")!)
        request.httpMethod = "HEAD"
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await session.data(for: request, delegate: self)
            return .time(clock.now - start)
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .notHTTP
        }
    }

    // A redirect is already an answer, and following it could leave this Mac.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
