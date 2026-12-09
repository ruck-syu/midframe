import AppKit
import Carbon.HIToolbox
import Metal
import XCTest
@testable import Midframe

final class FrameStoreAndStatsTests: XCTestCase {
    func testStoreEvictsOldestFramesAndResetsAtQuarterSecondGap() throws {
        let texture = try makeTexture()
        let store = FrameStore(capacity: 3)
        let initialGeneration = store.snapshot().generation

        for index in 0...4 {
            push(store, texture, index: index, at: Double(index) / 32)
        }
        XCTAssertEqual(store.all().map(\.index), [2, 3, 4])
        XCTAssertEqual(store.latest()?.index, 4)
        XCTAssertEqual(store.snapshot().generation, initialGeneration)

        push(store, texture, index: 5, at: 0.375)
        let reset = store.snapshot()
        XCTAssertEqual(reset.frames.map(\.index), [5])
        XCTAssertEqual(reset.generation, initialGeneration + 1)
        XCTAssertEqual(store.cadence().baseInterval, 1.0 / 60, accuracy: 1e-9)
        XCTAssertEqual(store.cadence().gameInterval, 1.0 / 60, accuracy: 1e-9)
    }

    func testStoreCadenceUsesLowerQuartileAndMedianOfLastEight() throws {
        let texture = try makeTexture()
        let store = FrameStore()
        let gaps = [12, 12, 16, 16, 16, 16, 16, 16, 16, 48, 32, 32, 64, 32, 32, 64]
        var time = 0.0
        push(store, texture, index: 0, at: time)
        for (index, gap) in gaps.enumerated() {
            time += Double(gap) / 1_000
            push(store, texture, index: index + 1, at: time)
        }

        let cadence = store.cadence()
        XCTAssertEqual(cadence.baseInterval, 0.016, accuracy: 1e-9)
        XCTAssertEqual(cadence.gameInterval, 0.032, accuracy: 1e-9)
        XCTAssertGreaterThan(cadence.interval, cadence.baseInterval)
    }

    func testStatsSeparatesPresentationTicksFromDistinctDraws() {
        let stats = Stats()
        stats.recordPresent(.source, glassLatency: nil)
        stats.recordPresent(.generated, glassLatency: nil)
        stats.recordPresent(.generated, drew: false, glassLatency: nil)
        stats.recordPresent(.held, drew: false, glassLatency: nil)
        stats.recordNeural(seconds: 0.012)
        stats.recordNeural(seconds: 0.016)
        stats.recordNeuralSkip()
        stats.recordNeuralFailure()

        let window = stats.roll()
        XCTAssertGreaterThan(window.presentFPS, 0)
        XCTAssertEqual(window.outputFPS / window.presentFPS, 0.5, accuracy: 1e-9)
        XCTAssertEqual(window.generatedFPS / window.presentFPS, 0.5, accuracy: 1e-9)
        XCTAssertEqual(window.drawnGeneratedFPS / window.presentFPS, 0.25, accuracy: 1e-9)
        XCTAssertEqual(window.neuralCoverage, 0.5, accuracy: 1e-9)
        XCTAssertEqual(window.neuralFailures, 1)

        let emptyWindow = stats.roll()
        XCTAssertEqual(emptyWindow.presentFPS, 0)
        XCTAssertEqual(emptyWindow.outputFPS, 0)
        XCTAssertEqual(emptyWindow.drawnGeneratedFPS, 0)
        XCTAssertEqual(emptyWindow.neuralFailures, 0)
        XCTAssertEqual(emptyWindow.neuralCoverage, window.neuralCoverage)

        stats.recordNeuralSkip()
        XCTAssertEqual(stats.roll().neuralCoverage, 0)
    }

    func testStatsRollsGateFractionAndLateLatchSavesPerWindow() {
        let stats = Stats()
        stats.recordGate(gated: false)
        stats.recordGate(gated: true)
        stats.recordGate(gated: false)
        stats.recordGate(gated: false)
        stats.recordLateLatchSave()
        stats.recordLateLatchSave()

        let window = stats.roll()
        XCTAssertEqual(window.gateFraction, 0.25)
        XCTAssertEqual(window.lateLatchSaves, 2)

        let emptyWindow = stats.roll()
        XCTAssertEqual(emptyWindow.gateFraction, 0)
        XCTAssertEqual(emptyWindow.lateLatchSaves, 0)

        stats.recordGate(gated: true)
        stats.recordLateLatchSave()
        let nextWindow = stats.roll()
        XCTAssertEqual(nextWindow.gateFraction, 1)
        XCTAssertEqual(nextWindow.lateLatchSaves, 1)
    }

    private func makeTexture() throws -> MTLTexture {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("CapturedFrame requires a Metal texture")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: 1, height: 1, mipmapped: false)
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func push(_ store: FrameStore, _ texture: MTLTexture, index: Int, at time: Double) {
        let frame = CapturedFrame(index: UInt64(index), texture: texture, displayTime: time,
                                  arrivalTime: time, aux: nil)
        store.push(frame, readyTime: time + 0.005)
    }
}

final class GlobalMotionTests: XCTestCase {
    func testTileOriginsDeduplicateClampedPositionsInOrder() {
        XCTAssertEqual(GlobalMotion.tileOrigins(width: 512, height: 512), [.zero])
        XCTAssertEqual(GlobalMotion.tileOrigins(width: 1280, height: 512),
                       [SIMD2(192, 0), SIMD2(32, 0), SIMD2(352, 0)])
        XCTAssertEqual(GlobalMotion.tileOrigins(width: 3456, height: 2168),
                       [SIMD2(736, 414), SIMD2(304, 143), SIMD2(1168, 143),
                        SIMD2(304, 685), SIMD2(1168, 685)])
    }
}

final class HotKeyAndProfileTests: XCTestCase {
    func testRejectsReservedMacOSNavigationShortcuts() throws {
        for (keyCode, characters, flags) in [
            (kVK_Tab, "\t", NSEvent.ModifierFlags.command),
            (kVK_Space, " ", .command),
            (kVK_Escape, "\u{1B}", [.command, .option]),
            (kVK_LeftArrow, "\u{F702}", .control),
        ] {
            let event = try keyDown(keyCode, characters, flags)
            XCTAssertEqual(KeyShortcut.validate(event: event), .failure(.reserved))
        }
    }

    func testRejectsReservedCommandLettersInActiveLayout() throws {
        for letter in ["q", "w"] {
            // Validation uses the active keyboard layout, so find the key that produces this letter.
            guard let keyCode = (0..<128).first(where: {
                KeyShortcut(keyCode: UInt32($0), carbonModifiers: 0).cocoaKeyEquivalent == letter
            }) else { throw XCTSkip("The active keyboard layout has no \(letter) key") }
            let event = try keyDown(keyCode, letter, .command)
            XCTAssertEqual(KeyShortcut.validate(event: event), .failure(.reserved), "⌘\(letter.uppercased())")
        }
    }

    func testShortcutFormattingAndAllowedFunctionKey() throws {
        let arrow = KeyShortcut(keyCode: UInt32(kVK_LeftArrow),
                                carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
        XCTAssertEqual(arrow.displayString, "⌃⌥⇧⌘←")
        XCTAssertEqual(arrow.cocoaKeyEquivalent, "\u{F702}")
        XCTAssertEqual(arrow.cocoaModifierMask, [.control, .option, .shift, .command])

        let event = try keyDown(kVK_F8, "\u{F70B}", .option)
        XCTAssertEqual(try KeyShortcut.validate(event: event).get().displayString, "⌥F8")
    }

    func testLegacyAppProfileDefaultsAutoStartToFalse() throws {
        let data = Data(#"{"content":"games","mode":2,"engine":"classic","halfResolution":true}"#.utf8)
        let profile = try JSONDecoder().decode(AppProfile.self, from: data)
        XCTAssertEqual(profile.content, .games)
        XCTAssertEqual(profile.mode, .x2)
        XCTAssertEqual(profile.engine, .classic)
        XCTAssertTrue(profile.halfResolution)
        XCTAssertFalse(profile.autoStart)
    }

    func testAppProfileRoundTripsWithAutoStartEnabled() throws {
        let profile = AppProfile(content: .video, mode: .x3, engine: .neural, halfResolution: false, autoStart: true)
        try assertRoundTrip(profile)
    }

    func testHDRAndHUDSettingsRoundTrip() throws {
        XCTAssertEqual(HDRMode.allCases.map(\.rawValue), ["auto", "on", "off"])
        for mode in HDRMode.allCases {
            XCTAssertEqual(HDRMode(rawValue: mode.rawValue), mode)
            try assertRoundTrip(mode)
        }
        for style in HUDStyle.allCases { try assertRoundTrip(style) }
        for corner in HUDCorner.allCases { try assertRoundTrip(corner) }
    }

    private func keyDown(_ keyCode: Int, _ characters: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false,
                                       keyCode: UInt16(keyCode)))
    }

    private func assertRoundTrip<Value: Codable & Equatable>(_ value: Value, file: StaticString = #filePath,
                                                             line: UInt = #line) throws {
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: data), value, file: file, line: line)
    }
}

final class TargetingTests: XCTestCase {
    func testCocoaRectFlipsYAxisUsingPrimaryScreenHeight() async {
        await MainActor.run {
            let height = NSScreen.screens.first?.frame.height ?? 0
            for rect in [CGRect(x: 20, y: 30, width: 300, height: 200),
                         CGRect(x: -300, y: -180, width: 200, height: 100)] {
                XCTAssertEqual(Targeting.cocoaRect(fromCG: rect),
                               CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height))
            }
        }
    }

    func testHDRModeLabels() {
        XCTAssertEqual(HDRMode.auto.label, "Auto")
        XCTAssertEqual(HDRMode.on.label, "On")
        XCTAssertEqual(HDRMode.off.label, "Off")
    }
}
