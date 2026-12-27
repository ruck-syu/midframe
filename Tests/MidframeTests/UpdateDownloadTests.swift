import os
import XCTest
@testable import Midframe

final class UpdateDownloadTests: XCTestCase {
    // Drive the serial delegate callbacks directly. The task is never resumed.
    private func receive(_ chunks: [Data], limit: Int, contentLength: Int? = nil,
                         error: URLError? = nil, progress: @escaping @Sendable (Int) -> Void = { _ in }) throws -> Data {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.invalid")!
        let task = session.dataTask(with: url)
        var result: Result<Data, Error>?
        let download = UpdateDownload(limit: limit, progress: progress) { result = $0 }
        let headers = contentLength.map { ["Content-Length": String($0)] }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
        download.urlSession(session, dataTask: task, didReceive: response) { disposition in
            XCTAssertEqual(disposition, (contentLength ?? 0) > limit ? .cancel : .allow)
        }
        for chunk in chunks {
            download.urlSession(session, dataTask: task, didReceive: chunk)
        }
        download.urlSession(session, task: task, didCompleteWithError: error)
        return try XCTUnwrap(result).get()
    }

    func testFragmentedResponseWithoutLengthReachesExactLimit() throws {
        let chunks = (0..<2048).map { Data(repeating: UInt8(truncatingIfNeeded: $0), count: 1024) }
        let limit = 2 * 1024 * 1024
        let progress = OSAllocatedUnfairLock(initialState: [Int]())
        let data = try receive(chunks, limit: limit) { count in
            progress.withLock { $0.append(count) }
        }
        XCTAssertEqual(data, chunks.reduce(into: Data()) { $0.append($1) })
        let counts = progress.withLock { $0 }
        XCTAssertEqual(counts.first, 1024)
        XCTAssertEqual(counts.last, limit)
    }

    func testLimitErrorTakesPrecedenceOverCancellation() {
        let bytes = Data([1, 2, 3, 4, 5])
        let cases: [(Int?, [Data])] = [
            (5, []),
            (nil, [bytes]),
            (nil, [bytes.prefix(4), bytes.suffix(1)]),
            (4, [bytes.prefix(3), bytes.suffix(2)])
        ]
        for (length, chunks) in cases {
            XCTAssertThrowsError(try receive(chunks, limit: 4, contentLength: length, error: URLError(.cancelled))) {
                XCTAssertEqual(($0 as? URLError)?.code, .dataLengthExceedsMaximum)
            }
        }
    }

    func testInterruptedResponsesDoNotReturnPartialData() {
        for code in [URLError.Code.networkConnectionLost, .cancelled] {
            XCTAssertThrowsError(try receive([Data([1]), Data([2])], limit: 4, error: URLError(code))) {
                XCTAssertEqual(($0 as? URLError)?.code, code)
            }
        }
    }
}
