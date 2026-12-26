import Foundation

/// A single request. All mutable transfer state stays on URLSession's serial
/// delegate queue. Bound the response even when the server omits Content-Length.
final class UpdateDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let progress: @Sendable (Int) -> Void
    private let completion: CheckedContinuation<Data, Error>
    private var data = Data()
    private var failure: Error?
    private var lastProgress = Date.distantPast

    private init(limit: Int, progress: @escaping @Sendable (Int) -> Void, completion: CheckedContinuation<Data, Error>) {
        self.limit = limit
        self.progress = progress
        self.completion = completion
    }

    static func fetch(_ url: URL, limit: Int, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> Data {
        guard url.scheme == "https" else { throw URLError(.secureConnectionFailed) }
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = UpdateDownload(limit: limit, progress: progress, completion: continuation)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = 600
            config.httpAdditionalHeaders = ["User-Agent": "Midframe-Updater"]
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: url).resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 {
            failure = UpdateError("Release unavailable. Check that the repository and release are public.")
        } else if status != 200 {
            failure = UpdateError("GitHub returned HTTP \(status ?? 0). Try again later.")
        } else if response.expectedContentLength > limit {
            failure = URLError(.dataLengthExceedsMaximum)
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        guard data.count + bytes.count <= limit else {
            failure = URLError(.dataLengthExceedsMaximum)
            dataTask.cancel()
            return
        }
        data.append(bytes)
        if data.count == limit || Date().timeIntervalSince(lastProgress) >= 0.1 {
            lastProgress = Date()
            progress(data.count)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = failure ?? error { completion.resume(throwing: error) }
        else { completion.resume(returning: data) }
    }
}
