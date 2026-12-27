import XCTest
@testable import Midframe

final class ProfilePersistenceTests: XCTestCase {
    func testLargeProfileLoadPreservesSettingsAndNonzeroDataOffsets() throws {
        var profiles: [String: AppProfile] = [:]
        for i in 0..<1_200 {
            profiles["name:雪/🎮{\(i)}"] = AppProfile(content: ContentType.allCases[i % 3],
                mode: AppModel.Mode.allCases[i % 4], engine: i % 7 == 0 ? .classic : .neural,
                halfResolution: i % 2 == 0, renderScale: i % 3 == 0 ? .half : nil, autoStart: i == 0)
        }
        let encoded = try AppProfile.encodeProfiles(profiles)
        XCTAssertGreaterThan(encoded.count, 64 * 1024)
        XCTAssertEqual(AppProfile.decodeProfiles(encoded), profiles)
        let padded = Data([0, 1]) + encoded
        XCTAssertEqual(AppProfile.decodeProfiles(padded.dropFirst(2)), profiles)
        profiles["name:雪/🎮{0}"]?.mode = .auto
        XCTAssertEqual(AppProfile.decodeProfiles(try AppProfile.encodeProfiles(profiles)), profiles)
    }

    func testLargeProfileLoadFallsBackToLossyDecoding() throws {
        let valid = AppProfile(content: .video, mode: .x3, engine: .classic, halfResolution: true)
        let profiles = Dictionary(uniqueKeysWithValues: (0..<1_000).map { ("app\($0)", valid) })
        let prefix = try AppProfile.encodeProfiles(profiles).dropLast()
        let row = #"{"content":"video","mode":3,"engine":"classic","halfResolution":true}"#
        func adding(_ suffix: String) -> Data { prefix + Data(suffix.utf8) }
        let escaped = adding(#","quoted\"key":\#(row),"broken":{"mode":4}}"#)
        XCTAssertEqual(AppProfile.decodeProfiles(escaped), profiles.merging(["quoted\"key": valid]) { $1 })
        let duplicate = adding(#","app0":{"content":"games","mode":1,"engine":"neural","halfResolution":false}}"#)
        XCTAssertEqual(AppProfile.decodeProfiles(duplicate),
                       try JSONDecoder().decode([String: AppProfile].self, from: duplicate))
        let nested = adding(#","legacy":{"extra":{"key":"}"},"content":"video","mode":3,"engine":"classic","halfResolution":true}}"#)
        XCTAssertEqual(AppProfile.decodeProfiles(nested), profiles.merging(["legacy": valid]) { $1 })
        XCTAssertTrue(AppProfile.decodeProfiles(adding(#","unterminated}"#)).isEmpty)
        XCTAssertTrue(AppProfile.decodeProfiles(adding(#","missing":{"mode":1}"#)).isEmpty)
        XCTAssertEqual(AppProfile.decodeProfiles(adding(#","broken":{"mode":4}}"#)), profiles)
    }

    func testProfileJSONMatchesCodableForRepeatedValuesAndEscapedKeys() throws {
        let keys = ["", "display:3-4-5", "name:🎮/日本語", "name:a\u{0}b\n\t\u{1f}",
                    #"name:quoted "title""#, #"name:C:\Games\Play.exe"#]
        var profiles: [String: AppProfile] = [:]
        XCTAssertEqual(try AppProfile.encodeProfiles(profiles), Data("{}".utf8))
        for content in ContentType.allCases {
            for mode in AppModel.Mode.allCases {
                for scale in RenderScale.allCases.map(Optional.some) + [nil] {
                    let profile = AppProfile(content: content, mode: mode, engine: .neural,
                                             halfResolution: scale == .half, renderScale: scale)
                    for key in keys {
                        profiles["\(profiles.count)\(key)"] = profile
                    }
                }
            }
        }
        profiles[""] = profiles.values.first
        let encoded = try AppProfile.encodeProfiles(profiles)
        let reference = try JSONEncoder().encode(profiles)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: reference) as? NSDictionary)
        XCTAssertEqual(try JSONDecoder().decode([String: AppProfile].self, from: encoded), profiles)
    }

    @MainActor
    func testEditingLegacyProfilesSkipsMalformedEntriesAndNormalizesEngine() async throws {
        let suite = "ProfilePersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = #"""
        {
            "legacy": {"content":"video","mode":3,"engine":"classic","halfResolution":true},
            "broken": {"mode":4},
            "saved": {"content":"games","mode":2,"engine":"neural","halfResolution":false,"autoStart":true}
        }
        """#
        defaults.set(Data(legacy.utf8), forKey: "appProfiles")
        defaults.set("saved", forKey: "selectedApp")
        let model = AppModel(defaults: defaults)
        model.mode = .off
        let data = try XCTUnwrap(defaults.data(forKey: "appProfiles"))
        XCTAssertEqual(try JSONDecoder().decode([String: AppProfile].self, from: data), [
            "legacy": AppProfile(content: .video, mode: .x3, engine: .neural, halfResolution: true),
            "saved": AppProfile(content: .games, mode: .off, engine: .neural, halfResolution: false, autoStart: true)
        ])
    }

    @MainActor
    func testEditsPersistImmediatelyAndPreserveOtherProfiles() async throws {
        let suite = "ProfilePersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let key = #"name:C:\Games\Player "2".exe"#
        var profiles: [String: AppProfile] = [:]
        for i in 0..<1_000 {
            profiles["com.example.\(i)"] = AppProfile(content: .video, mode: .x2, engine: .neural,
                                                     halfResolution: false, renderScale: .native)
        }
        profiles[key] = AppProfile(content: .games, mode: .auto, engine: .neural,
                                   halfResolution: false, autoStart: true)
        defaults.set(key, forKey: "selectedApp")
        defaults.set(try JSONEncoder().encode(profiles), forKey: "appProfiles")
        let model = AppModel(defaults: defaults)

        func readProfiles() throws -> [String: AppProfile] {
            let data = try XCTUnwrap(defaults.data(forKey: "appProfiles"))
            return try JSONDecoder().decode([String: AppProfile].self, from: data)
        }

        model.mode = .x3
        profiles[key]?.mode = .x3
        XCTAssertEqual(try readProfiles(), profiles)
        model.renderScale = .half
        profiles[key]?.renderScale = .half
        profiles[key]?.halfResolution = true
        XCTAssertEqual(try readProfiles(), profiles)
        model.autoStartForSelectedApp = false
        profiles[key]?.autoStart = false
        XCTAssertEqual(try readProfiles(), profiles)
        model.resetCurrentProfile()
        profiles.removeValue(forKey: key)
        XCTAssertEqual(try readProfiles(), profiles)
        XCTAssertFalse(AppModel(defaults: defaults).hasSavedProfileForCurrentTarget)

        model.content = .anime
        profiles[key] = AppProfile(content: .anime, mode: .x3, engine: .neural,
                                   halfResolution: true, renderScale: .half)
        XCTAssertEqual(try readProfiles(), profiles)
        let reloaded = AppModel(defaults: defaults)
        XCTAssertTrue(reloaded.hasSavedProfileForCurrentTarget)
        XCTAssertEqual(reloaded.content, .anime)
        XCTAssertFalse(reloaded.autoStartForSelectedApp)
    }
}
