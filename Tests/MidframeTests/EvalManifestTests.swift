import XCTest
@testable import Midframe

final class EvalManifestTests: XCTestCase {
    func testJSONDecodingAndDefaults() throws {
        let manifest = [
            "\u{FEFF}" + #"{"frames":["猫","a\nb","\u00e9"],"split":"custom","t":2.5e-1}"#,
            "", "not JSON", "{}", #"{"frames":["a",2,"c"]}"#, #"{"frames":["a","b"]}"#,
            #"{"frames":["a","b","c","d"]}"#,
            #"{"video":false,"content":42,"split":null,"frames":["a","b","c"],"t":"0.9"}"#,
        ].joined(separator: "\n")
        let rows = try Eval.manifestRows(manifest, options: .init(split: "all"))
        XCTAssertEqual(rows.map(\.frames), [["猫", "a\nb", "é"], ["a", "b", "c"]])
        XCTAssertEqual(rows.map(\.video), ["?", "?"])
        XCTAssertEqual(rows.map(\.content), ["video", "video"])
        XCTAssertEqual(rows.map(\.split), ["custom", nil])
        XCTAssertEqual(rows.map(\.t), [0.25, nil])
        XCTAssertThrowsError(try Eval.manifestRows(manifest, options: .init(split: "val")))
    }

    func testCRLFMatchesStringSplitEvenAtChunkBoundary() throws {
        let line = #"{"frames":["a","b","c"]}"#
        let long = String(repeating: " ", count: 128 * 1024) + line
        let manifest = long + "\r\n" + line + "\n" + line + "\r\n"
        // String.split(separator: "\n") leaves the first two objects on one invalid line.
        let rows = try Eval.manifestRows(manifest, options: .init(split: "all"))
        XCTAssertEqual(rows.map(\.frames), [["a", "b", "c"]])
    }

    func testSampleFollowsFileOrderAfterFilteringAcrossChunks() throws {
        let skipped = String(repeating: "x", count: 150_000)
        let lines = (0..<6000).map { i in
            let split = i.isMultiple(of: 3) ? "選択" : "other"
            return #"{"video":"\#(i)","split":"\#(split)","frames":["a","b","c"]}"#
        }
        let manifest = ([skipped] + lines.prefix(3000) + [skipped, skipped] + lines.suffix(3000))
            .joined(separator: "\n")
        let all = try Eval.manifestRows(manifest, options: .init(split: "選択", limit: 2000))
        XCTAssertEqual(all.map(\.video), stride(from: 0, to: 6000, by: 3).map(String.init))
        let step = Double(all.count) / 137
        let sample = try Eval.manifestRows(manifest, options: .init(split: "選択", limit: 137))
        XCTAssertEqual(sample.map(\.video), (0..<137).map { all[Int(Double($0) * step)].video })
    }
}
