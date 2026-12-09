import XCTest
@testable import Midframe

final class CLITests: XCTestCase {
    func testParseDisplayOptions() throws {
        let options = try parseArgs(["display", "--hdr", "on", "--dump", "/tmp/dumps",
                                     "--mode", "2", "--content", "video"])

        XCTAssertEqual(options.hdrMode, .on)
        XCTAssertEqual(options.dumpDir?.path, "/tmp/dumps")
        XCTAssertEqual(options.multiplier, 2)
        XCTAssertEqual(options.content, .video)
    }

    func testParseArgsRejectsInvalidHDRMode() {
        XCTAssertThrowsError(try parseArgs(["display", "--hdr", "bogus"])) { error in
            XCTAssertTrue(error is FGError)
        }
    }

    func testParseReplayOptions() throws {
        let options = try XCTUnwrap(Eval.parseReplay(["/tmp/pair", "--content", "games", "--engine", "classic",
                                                      "--t", "0.25", "--out", "/tmp/out"]))

        XCTAssertEqual(options.dir.path, "/tmp/pair")
        XCTAssertEqual(options.content, .games)
        XCTAssertEqual(options.engine, .classic)
        XCTAssertEqual(options.t, 0.25)
        XCTAssertEqual(options.out?.path, "/tmp/out")
    }

    func testParseReplayRequiresDirectory() {
        XCTAssertNil(Eval.parseReplay([]))
        XCTAssertNil(Eval.parseReplay(["--content", "games"]))
    }

    func testLogLineMatchesLegacyBytes() async {
        await MainActor.run {
            let snapshot = Stats.Snapshot(flowMs: 3.25, presentOffsetMs: 0.5, drawableWaitMs: 1.5,
                                          drawableMisses: 2, delayMs: 25, neuralMs: 8.5, neuralCoverage: 0.75,
                                          gateFraction: 0.25, lateLatchSaves: 3)
            let summary = "src  48.0 fps (raw  60.0) │ out  96.0 │ gen  48.0 │ hold  1.0 │ glass  33.5 ms │ arrive  4.5 ms"
            let delay = "delay 25.0 [src8.0 ready4.0 lead10.0 m2.0 Δ+1.0] ms t0.50"
            let options = Options(multiplier: 2, content: .games, logStats: true)

            let line = Session.statsLine(snapshot, summary: summary, options: options, engine: .neural,
                                         engineNote: " (fast model)", delayBreakdown: delay)

            let expected = " src  48.0 fps (raw  60.0) │ out  96.0 │ gen  48.0 │ hold  1.0 │ glass  33.5 ms │ arrive  4.5 ms"
                + " │ flow 3.25 ms │ model  8.5 ms  75% │ delay 25.0 [src8.0 ready4.0 lead10.0 m2.0 Δ+1.0] ms t0.50"
                + " present+0.5 ms wait1.5 miss2 │ Games · 2x · Neural (fast model) "
            XCTAssertEqual(Array(line.utf8), Array(expected.utf8), line)
        }
    }
}
