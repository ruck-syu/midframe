import XCTest
@testable import Midframe

// MIDFRAME_PROFILE_BENCHMARK=1 swift test -c release --filter ProfilePersistenceBenchmark
final class ProfilePersistenceBenchmark: XCTestCase {
    @MainActor
    func testProfilePersistence() async throws {
        guard ProcessInfo.processInfo.environment["MIDFRAME_PROFILE_BENCHMARK"] == "1" else {
            throw XCTSkip("Set MIDFRAME_PROFILE_BENCHMARK=1 to run the release benchmark")
        }
        for count in [100, 1_000, 10_000] {
            try measureProfiles(count)
        }
    }

    @MainActor
    private func measureProfiles(_ count: Int) throws {
        let suite = "ProfilePersistenceBenchmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let keys = (0..<count).map { "com.example.player.\($0)" }
        let profiles = Dictionary(uniqueKeysWithValues: keys.enumerated().map { i, key in
            (key, AppProfile(content: ContentType.allCases[i % 3], mode: AppModel.Mode.allCases[i % 4],
                             engine: .neural, halfResolution: i % 5 == 3,
                             renderScale: i % 5 == 4 ? nil : RenderScale.allCases[i % 5], autoStart: i == 0))
        })
        let data = try AppProfile.encodeProfiles(profiles)
        defaults.set(keys[0], forKey: "selectedApp")
        defaults.set([keys[0]], forKey: "midframe.autoStartApps")
        defaults.set(data, forKey: "appProfiles")

        var samples: [String: [Double]] = [:]
        for iteration in 0...9 {
            func timed<T>(_ label: String, _ operation: () throws -> T) rethrows -> T {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try operation()
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if iteration > 0 { samples[label, default: []].append(Double(elapsed) / 1e6) }
                return result
            }

            let model = timed("init") { AppModel(defaults: defaults) }
            XCTAssertTrue(model.autoStartForSelectedApp)
            timed("firstMode") { model.mode = .x2 }
            for _ in 0..<4 {
                timed("repeatMode") { model.mode = model.mode == .x2 ? .x3 : .x2 }
            }
            timed("content") { model.content = .video }
            timed("scale") { model.renderScale = .half }
            timed("disableAutoStart") { model.autoStartForSelectedApp = false }
            timed("reset") { model.resetCurrentProfile() }
            timed("insert") { model.mode = .auto }
            model.selectedApp = keys[1]
            timed("otherMode") { model.mode = .x3 }

            let savedData = try XCTUnwrap(defaults.data(forKey: "appProfiles"))
            let saved = try JSONDecoder().decode([String: AppProfile].self, from: savedData)
            XCTAssertEqual(saved.count, count)
            XCTAssertEqual(saved[keys[0]]?.mode, .auto)
            XCTAssertEqual(saved[keys[1]]?.mode, .x3)
            defaults.set(keys[0], forKey: "selectedApp")
            defaults.set([keys[0]], forKey: "midframe.autoStartApps")
            let encoded = try timed("encode") { try JSONEncoder().encode(profiles) }
            timed("setData") { defaults.set(encoded, forKey: "appProfiles") }
            let legacy = timed("initSystemEncoder") { AppModel(defaults: defaults) }
            XCTAssertTrue(legacy.autoStartForSelectedApp)
            // Measure startup using the same repeated profile bytes that the app saves.
            defaults.set(data, forKey: "appProfiles")
        }
        for label in samples.keys.sorted() {
            let values = samples[label]!
            let sorted = values.sorted()
            let median = (sorted[(values.count - 1) / 2] + sorted[values.count / 2]) / 2
            let raw = values.map { String(format: "%.4f", $0) }.joined(separator: ",")
            print("profiles \(count) bytes \(data.count) \(label) ms \(String(format: "%.4f", median)) samples \(raw)")
        }
    }
}
