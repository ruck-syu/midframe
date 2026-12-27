import Darwin
import Foundation

/// A single request. All mutable transfer state stays on URLSession's serial
/// delegate queue. Bound the response even when the server omits Content-Length.
final class UpdateDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private enum Sink {
        case memory
        case file(URL, FileHandle, Int)
    }

    private final class TransferControl: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var isCancelled = false

        func start(_ task: URLSessionDataTask) {
            let shouldCancel = lock.withLock { () -> Bool in
                if isCancelled { return true }
                self.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
            } else {
                task.resume()
            }
        }

        func cancel() {
            let active = lock.withLock { () -> URLSessionDataTask? in
                isCancelled = true
                return task
            }
            active?.cancel()
        }
    }

    private let limit: Int
    private let progress: @Sendable (Int) -> Void
    private let finishData: ((Result<Data, Error>) -> Void)?
    private let finishFile: ((Result<URL, Error>) -> Void)?
    private var sink: Sink
    // Mutate in place. Extracting Data from the enum keeps a second owner alive during append.
    private var buffer = Data()
    private var failure: Error?
    private var lastProgress = Date.distantPast

    init(limit: Int, progress: @escaping @Sendable (Int) -> Void,
         finishData: @escaping (Result<Data, Error>) -> Void) {
        self.limit = limit
        self.progress = progress
        self.finishData = finishData
        self.finishFile = nil
        self.sink = .memory
    }

    private init(fileURL: URL, handle: FileHandle, limit: Int, progress: @escaping @Sendable (Int) -> Void,
                 finishFile: @escaping (Result<URL, Error>) -> Void) {
        self.limit = limit
        self.progress = progress
        self.finishData = nil
        self.finishFile = finishFile
        self.sink = .file(fileURL, handle, 0)
    }

    static func fetch(_ url: URL, limit: Int, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> Data {
        guard url.scheme == "https" else { throw URLError(.secureConnectionFailed) }
        try Task.checkCancellation()
        let control = TransferControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = UpdateDownload(limit: limit, progress: progress) { result in
                    continuation.resume(with: result)
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForResource = 600
                config.httpAdditionalHeaders = ["User-Agent": "Midframe-Updater"]
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: url)
                control.start(task)
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            control.cancel()
        }
    }

    /// Streams an HTTPS download directly to a private temporary file (mode 0600).
    /// Callers own the returned URL and should delete it when done; on error or
    /// cancellation the partial file is removed before throwing.
    static func fetchToFile(_ url: URL, limit: Int, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> URL {
        guard url.scheme == "https" else { throw URLError(.secureConnectionFailed) }
        try Task.checkCancellation()
        let (fileURL, handle) = try createPrivateTempFile()
        let control = TransferControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = UpdateDownload(fileURL: fileURL, handle: handle, limit: limit, progress: progress) { result in
                    continuation.resume(with: result)
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForResource = 600
                config.httpAdditionalHeaders = ["User-Agent": "Midframe-Updater"]
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: url)
                control.start(task)
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            control.cancel()
        }
    }

    private static func createPrivateTempFile() throws -> (URL, FileHandle) {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appending(path: "midframe-dl-\(UUID().uuidString).tmp")
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true))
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
        let newCount: Int
        switch sink {
        case .memory:
            guard bytes.count <= limit, buffer.count <= limit - bytes.count else {
                failure = URLError(.dataLengthExceedsMaximum)
                dataTask.cancel()
                return
            }
            buffer.append(bytes)
            newCount = buffer.count
        case .file(let fileURL, let handle, let count):
            guard bytes.count <= limit, count <= limit - bytes.count else {
                failure = URLError(.dataLengthExceedsMaximum)
                dataTask.cancel()
                return
            }
            do {
                try handle.write(contentsOf: bytes)
            } catch {
                failure = error
                dataTask.cancel()
                return
            }
            newCount = count + bytes.count
            sink = .file(fileURL, handle, newCount)
        }
        if newCount == limit || Date().timeIntervalSince(lastProgress) >= 0.1 {
            lastProgress = Date()
            progress(newCount)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finalError = failure ?? error
        switch sink {
        case .memory:
            if let finalError {
                finishData?(.failure(finalError))
            } else {
                finishData?(.success(buffer))
            }
        case .file(let fileURL, let handle, _):
            try? handle.synchronize()
            try? handle.close()
            if let finalError {
                try? FileManager.default.removeItem(at: fileURL)
                finishFile?(.failure(finalError))
            } else {
                finishFile?(.success(fileURL))
            }
        }
    }
}
