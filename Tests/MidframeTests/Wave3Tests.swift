import Foundation
import XCTest
@testable import Midframe

final class Wave3Tests: XCTestCase {
    func testPowerPolicyOnACAndBattery() {
        for thermalState in [ProcessInfo.ThermalState.nominal, .fair] {
            let pluggedIn = PowerState(thermalState: thermalState, isLowPowerMode: false, onBattery: false)
            XCTAssertTrue(PowerMonitor.Policy.allowANEKeepWarm(pluggedIn))
            XCTAssertFalse(PowerMonitor.Policy.preferClassicForEfficiency(pluggedIn))
            XCTAssertNil(PowerMonitor.Policy.statusBadge(pluggedIn))

            let battery = PowerState(thermalState: thermalState, isLowPowerMode: false, onBattery: true)
            XCTAssertFalse(PowerMonitor.Policy.allowANEKeepWarm(battery))
            XCTAssertFalse(PowerMonitor.Policy.preferClassicForEfficiency(battery))
            XCTAssertNil(PowerMonitor.Policy.statusBadge(battery))
        }
    }

    func testPowerPolicyInLowPowerModeAndUnderThermalPressure() {
        let lowPower = PowerState(thermalState: .nominal, isLowPowerMode: true, onBattery: false)
        XCTAssertFalse(PowerMonitor.Policy.allowANEKeepWarm(lowPower))
        XCTAssertTrue(PowerMonitor.Policy.preferClassicForEfficiency(lowPower))
        XCTAssertEqual(PowerMonitor.Policy.statusBadge(lowPower), "Low Power")

        for thermalState in [ProcessInfo.ThermalState.serious, .critical] {
            let hot = PowerState(thermalState: thermalState, isLowPowerMode: false, onBattery: false)
            XCTAssertFalse(PowerMonitor.Policy.allowANEKeepWarm(hot))
            XCTAssertTrue(PowerMonitor.Policy.preferClassicForEfficiency(hot))
            XCTAssertEqual(PowerMonitor.Policy.statusBadge(hot), "Thermal")
        }
    }

    func testExtractsGameNamesFromWineLaunchers() {
        XCTAssertEqual(Targeting.extractWindowsProgram(exePath: "wine", argv: ["wine", #"C:\Games\P3R\P3R.exe"#]),
                       "P3R")
        XCTAssertEqual(Targeting.extractWindowsProgram(
            exePath: "wine64-preloader", argv: ["wine64-preloader", #"C:\Program Files\Game\EldenRing.exe"#]),
            "EldenRing")
        XCTAssertEqual(Targeting.extractWindowsProgram(
            exePath: "wineloader64", argv: ["--", "/Users/u/Game/Hades2.EXE"]), "Hades2")
    }

    func testIgnoresWindowsSystemHelpersAndNonWineProcesses() {
        for helper in ["explorer.exe", "conhost.exe", "services.exe", "winedevice.exe", "start.exe"] {
            XCTAssertNil(Targeting.extractWindowsProgram(exePath: "wine", argv: ["wine", helper]), helper)
        }
        XCTAssertEqual(Targeting.extractWindowsProgram(exePath: "wine",
                                                       argv: ["wine", "start.exe", "Cyberpunk2077.exe"]),
                       "Cyberpunk2077")
        XCTAssertNil(Targeting.extractWindowsProgram(exePath: "/Applications/Safari.app/Contents/MacOS/Safari",
                                                      argv: ["Safari", "P3R.exe"]))
    }

    func testRecorderBuildsAllCompleteTripletsAtEachGap() {
        let timestamps = [0.0, 0.016, 0.032, 0.048, 0.064]
        let frames = timestamps.enumerated().map { (path: "\($0.offset).png", displayTime: $0.element) }
        let triplets = Recorder.buildTriplets(frames: frames, gaps: [1, 2])

        XCTAssertEqual(triplets.count, 4)
        XCTAssertEqual(triplets.filter { $0.gap == 1 }.map(\.frames),
                       [["0.png", "1.png", "2.png"], ["1.png", "2.png", "3.png"], ["2.png", "3.png", "4.png"]])
        XCTAssertEqual(triplets.filter { $0.gap == 2 }.map(\.frames), [["0.png", "2.png", "4.png"]])
        for triplet in triplets {
            XCTAssertEqual(triplet.t, 0.5, accuracy: 1e-9)
        }
    }

    func testRecorderNormalizesUnevenTimesAndWritesManifestRows() throws {
        let frames = [(path: "native/\"a\".png", displayTime: 1.0),
                      (path: "native/雪\\b\n.png", displayTime: 1.02),
                      (path: "native/🎮\t c.png", displayTime: 1.08),
                      (path: "native/d.png", displayTime: 1.10)]
        let triplets = Recorder.buildTriplets(frames: frames, gaps: [1])
        XCTAssertEqual(triplets.count, 2)
        for (index, triplet) in triplets.prefix(2).enumerated() {
            let a = frames[index].displayTime, b = frames[index + 1].displayTime, c = frames[index + 2].displayTime
            XCTAssertEqual(triplet.t, (b - a) / (c - a), accuracy: 1e-12)
        }

        let video = "clip \"one\"\\\r\n雪"
        let data = try Recorder.encodeJSONL(triplets, video: video, content: "sports", split: "train", fps: 59.97)
        let manifest = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(manifest.hasSuffix("\n"))
        XCTAssertFalse(manifest.contains(#"\/"#))
        let lines = manifest.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 2)
        for (line, triplet) in zip(lines, triplets) {
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            // Eval consumes frames, split, video and content. Check the recorder metadata too.
            XCTAssertEqual(Set(row.keys), ["frames", "t", "gap", "video", "content", "split", "fps", "a", "b", "c"])
            XCTAssertEqual(row["frames"] as? [String], triplet.frames)
            XCTAssertEqual(try XCTUnwrap(row["t"] as? Double), triplet.t, accuracy: 1e-12)
            XCTAssertEqual(row["gap"] as? Int, triplet.gap)
            XCTAssertEqual(row["video"] as? String, video)
            XCTAssertEqual(row["content"] as? String, "sports")
            XCTAssertEqual(row["split"] as? String, "train")
            XCTAssertEqual(row["fps"] as? Double, 59.97)
            XCTAssertEqual(row["a"] as? String, triplet.a)
            XCTAssertEqual(row["b"] as? String, triplet.b)
            XCTAssertEqual(row["c"] as? String, triplet.c)
        }
    }

    func testRecorderManifestPreservesSourceGapsAndSplitOrderAfterDrops() throws {
        let frames = [0, 2, 4, 5, 6, 7, 8].map {
            Recorder.RecordedFrame(path: "train/\($0).jpg", displayTime: Double($0), sourceIndex: $0)
        }
        let triplets = Recorder.buildTriplets(frames: frames, gaps: [1, 2])
        XCTAssertEqual(triplets.map(\.gap), [2, 2, 1, 2, 1, 1])
        let data = try Recorder.encodeJSONL(assignments: Recorder.assignTrainValSplits(triplets),
                                            video: "clip", fps: 60)
        let rows = try data.split(separator: 0x0A).map { line in
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            let sorted = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
            XCTAssertEqual(line, sorted)
            return row
        }
        XCTAssertEqual(rows.map { $0["split"] as? String }, ["train", "val"])
        XCTAssertEqual(rows.map { $0["gap"] as? Int }, [2, 1])
        XCTAssertEqual(rows.map { $0["frames"] as? [String] }, [
            ["train/0.jpg", "train/2.jpg", "train/4.jpg"],
            ["train/6.jpg", "train/7.jpg", "train/8.jpg"]
        ])
    }

    func testRecorderManifestEmptyInputAndNonFiniteNumbers() throws {
        XCTAssertTrue(try Recorder.encodeJSONL([]).isEmpty)
        let valid = Recorder.Triplet(a: "a", b: "b", c: "c", t: 0.5, gap: 1)
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try Recorder.encodeJSONL([valid], fps: value))
            let invalid = Recorder.Triplet(a: "a", b: "b", c: "c", t: value, gap: 1)
            XCTAssertThrowsError(try Recorder.encodeJSONL([valid, invalid]))
        }
    }

    func testRecorderParsesAppOptions() throws {
        let options = try XCTUnwrap(Recorder.parse(["--app", "P3R", "--seconds", "15", "--out", "/tmp/rec"]))
        guard case .app(let name) = options.target else {
            return XCTFail("Expected an app target")
        }
        XCTAssertEqual(name, "P3R")
        XCTAssertEqual(options.seconds, 15)
        XCTAssertEqual(options.out, URL(fileURLWithPath: "/tmp/rec", isDirectory: true))
    }

    func testRecorderRejectsInvalidArguments() {
        for args in [
            [],
            ["app", "P3R"],
            ["--out", "/tmp/rec"],
            ["app", "P3R", "--out"],
            ["app", "P3R", "--seconds", "invalid", "--out", "/tmp/rec"],
            ["app", "P3R", "--unknown", "--out", "/tmp/rec"],
        ] {
            XCTAssertNil(Recorder.parse(args), "\(args)")
        }
    }

    func testDebugViewRawValuesAndModes() {
        XCTAssertEqual(DebugView.allCases.map(\.rawValue), ["off", "flow", "branch", "kind"])
        XCTAssertEqual(DebugView.off.mode, 0)
        XCTAssertEqual(DebugView.flow.mode, 1)
        XCTAssertEqual(DebugView.branch.mode, 2)
        XCTAssertEqual(DebugView.kind.mode, 3)
    }

    func testStatsRollsNeuralAndWarmCountersAndPreservesPowerThrottle() {
        let stats = Stats()
        stats.recordNeuralDeadlineSkip()
        stats.recordNeuralDeadlineSkip()
        stats.recordANEWarmTick()
        stats.setPowerThrottle("Thermal")

        let first = stats.roll()
        XCTAssertEqual(first.neuralDeadlineSkips, 2)
        XCTAssertEqual(first.aneWarmTicks, 1)
        XCTAssertEqual(first.powerThrottle, "Thermal")

        let second = stats.roll()
        XCTAssertEqual(second.neuralDeadlineSkips, 0)
        XCTAssertEqual(second.aneWarmTicks, 0)
        XCTAssertEqual(second.powerThrottle, "Thermal")

        stats.setPowerThrottle(nil)
        XCTAssertNil(stats.roll().powerThrottle)
    }

    func testCLIWave4FlagsParse() throws {
        for (arg, expected) in [("off", DebugView.off), ("flow", .flow), ("branch", .branch), ("kind", .kind)] {
            let parsed = try parseArgs(["display", "0", "--debug-view", arg])
            XCTAssertEqual(parsed.debugView, expected)
        }
        let warm = try parseArgs(["app", "P3R", "--keep-warm", "--show-flow"])
        XCTAssertTrue(warm.keepANEWarm)
        XCTAssertEqual(warm.debugView, .flow)
        XCTAssertThrowsError(try parseArgs(["display", "0", "--debug-view", "invalid"]))
    }
}
