import XCTest
@testable import Midframe

final class Wave7Tests: XCTestCase {
    func testLegacyGamesUseDisplayDependentDefault() {
        for halfResolution in [false, true] {
            let profile = AppProfile(content: .games, mode: .x2, engine: .classic, halfResolution: halfResolution)

            XCTAssertNil(profile.renderScale)
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: true), .quality)
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: true).factor, 0.75)
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: false), .native)
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: false).factor, 1.0)
        }
    }

    func testLegacyVideoHonorsHalfResolution() {
        var profile = AppProfile(content: .video, mode: .x2, engine: .classic, halfResolution: true)

        XCTAssertEqual(profile.effectiveRenderScale(isRetina: true), .half)
        XCTAssertEqual(profile.effectiveRenderScale(isRetina: false), .half)
        XCTAssertEqual(profile.effectiveRenderScale(isRetina: true).factor, 0.5)

        profile.halfResolution = false
        XCTAssertEqual(profile.effectiveRenderScale(isRetina: true), .native)
        XCTAssertEqual(profile.effectiveRenderScale(isRetina: false), .native)
    }

    func testExplicitRenderScaleOverridesDefaults() {
        var profile = AppProfile(content: .games, mode: .x2, engine: .classic, halfResolution: true)
        for scale in [RenderScale.native, .performance] {
            profile.renderScale = scale
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: true), scale)
            XCTAssertEqual(profile.effectiveRenderScale(isRetina: false), scale)
        }
        XCTAssertEqual(RenderScale.performance.factor, 0.67)
    }

    func testRenderScaleRoundTripsAndLegacyJSONStillDecodes() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let profile = AppProfile(content: .games, mode: .x2, engine: .classic,
                                 halfResolution: false, renderScale: .performance)
        let encoded = try encoder.encode(profile)
        XCTAssertEqual(try decoder.decode(AppProfile.self, from: encoded), profile)

        let legacyData = Data(#"{"content":"video","mode":2,"engine":"classic","halfResolution":true}"#.utf8)
        let legacy = try decoder.decode(AppProfile.self, from: legacyData)
        XCTAssertNil(legacy.renderScale)
        XCTAssertTrue(legacy.halfResolution)
        XCTAssertEqual(legacy.effectiveRenderScale(isRetina: true), .half)
        XCTAssertEqual(try decoder.decode(AppProfile.self, from: encoder.encode(legacy)), legacy)
    }

    func testAppModelPersistsExplicitScaleAndLegacyHalfResolutionFlag() async throws {
        try await MainActor.run {
            let suite = "Wave7Tests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("com.example.player", forKey: "selectedApp")
            defaults.set("video", forKey: "content")

            let model = AppModel(defaults: defaults)
            model.renderScale = .half
            XCTAssertTrue(defaults.bool(forKey: "halfResolution"))
            XCTAssertEqual(AppModel(defaults: defaults).renderScale, .half)

            model.renderScale = .performance
            XCTAssertFalse(defaults.bool(forKey: "halfResolution"))
            let savedData = try XCTUnwrap(defaults.data(forKey: "appProfiles"))
            let profiles = try JSONDecoder().decode([String: AppProfile].self, from: savedData)
            let profile = try XCTUnwrap(profiles[model.selectedApp])
            XCTAssertEqual(profile.renderScale, .performance)
            XCTAssertFalse(profile.halfResolution)

            let reloaded = AppModel(defaults: defaults)
            XCTAssertEqual(reloaded.renderScale, .performance)
            reloaded.perAppProfilesEnabled = false
            XCTAssertEqual(reloaded.renderScale, .performance)
        }
    }
}
