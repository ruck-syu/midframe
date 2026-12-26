import CryptoKit
import Security
import XCTest
@testable import Midframe

final class UpdateTests: XCTestCase {
    private let repository = ReleaseRepository("owner/distribution")!
    private let current = ReleaseVersion("0.7.0")!
    private let manifest = """
    {
      "version": "0.10.0", "notes": "  Faster playback.\\n", "size": 3,
      "url": "http://example.invalid",
      "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    }
    """

    func testStableVersionsCompareNumerically() {
        XCTAssertLessThan(current, ReleaseVersion("0.10.0")!)
        XCTAssertLessThan(ReleaseVersion("1.1.9")!, ReleaseVersion("1.1.10")!)
        XCTAssertGreaterThan(ReleaseVersion("2.0.0")!, ReleaseVersion("1.99.99")!)
        XCTAssertEqual(current, ReleaseVersion("0.7.0"))
        for value in ["", "v0.7.0", "0.7", "0.07.0", "0.7.0-rc.1", "-1.0.0", "0.7.0.1", "0..7.0", "0.7.+1"] {
            XCTAssertNil(ReleaseVersion(value), value)
        }
    }

    func testManifestSelectsOnlyTheExpectedAssetAndChecksBytes() throws {
        XCTAssertEqual(repository.latest.absoluteString,
                       "https://github.com/owner/distribution/releases/latest/download/latest.json")
        let release = try XCTUnwrap(UpdateRelease.parse(Data(manifest.utf8), repository: repository, current: current))
        XCTAssertEqual(release.version.string, "0.10.0")
        XCTAssertEqual(release.notes, "Faster playback.")
        XCTAssertEqual(release.url.absoluteString,
                       "https://github.com/owner/distribution/releases/download/v0.10.0/Midframe-0.10.0.zip")
        XCTAssertNoThrow(try release.verify(Data("abc".utf8)))
        XCTAssertThrowsError(try release.verify(Data("abd".utf8)))
        XCTAssertThrowsError(try release.verify(Data("ab".utf8)))
        for installed in ["0.10.0", "0.11.0"] {
            XCTAssertNil(try UpdateRelease.parse(Data(manifest.utf8), repository: repository,
                                                 current: ReleaseVersion(installed)!))
        }
    }

    func testManifestNotesAreBounded() throws {
        let hugeNotes = String(repeating: "a", count: UpdateRelease.maxNotesLength + 500)
        let payload = """
        {
          "version": "0.10.0", "notes": "\(hugeNotes)", "size": 3,
          "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        }
        """
        let release = try XCTUnwrap(UpdateRelease.parse(Data(payload.utf8), repository: repository, current: current))
        XCTAssertEqual(release.notes.count, UpdateRelease.maxNotesLength)
        XCTAssertTrue(release.notes.hasSuffix("…"))
    }

    func testInvalidManifestAndRepository() {
        for name in ["../../evil", "owner/project/extra", "owner/..", "host?x/name", "https://host"] {
            XCTAssertNil(ReleaseRepository(name))
        }
        for (original, replacement) in [("0.10.0", "0.10.0-beta"), ("notes", "missing"),
                                        ("sha256", "md5"), ("ba7816bf", ""), ("\"size\": 3", "\"size\": -1"),
                                        ("\"size\": 3", "\"size\": 268435457")] {
            let bad = manifest.replacingOccurrences(of: original, with: replacement)
            XCTAssertThrowsError(try UpdateRelease.parse(Data(bad.utf8), repository: repository, current: current))
        }
        XCTAssertThrowsError(try UpdateRelease.parse(Data(), repository: repository, current: current))
    }

    func testCheckOnEachLaunchAndOnceDailyWhileRunning() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: nil, now: now), 0)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now, now: now, launch: true), 0)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now, now: now), 86_400)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-86_399), now: now), 1)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-86_400), now: now), 0)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-200_000), now: now), 0)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(10), now: now), 0)
    }

    func testNonHTTPSIsRejectedBeforeConnecting() async {
        do {
            _ = try await UpdateDownload.fetch(URL(string: "http://example.invalid")!, limit: 1024)
            XCTFail("Accepted HTTP")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .secureConnectionFailed)
        }
    }

    func testTranslocatedAppCannotBeReplaced() {
        XCTAssertThrowsError(try UpdateInstaller.preflight(URL(filePath: "/private/AppTranslocation/X/Midframe.app")))
    }

    func testFailedChecksRetryHourlyAndOnlySuccessCountsAsChecked() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Failure with no earlier success, or newer than the last success: retry after an hour.
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: nil, lastFailure: now, now: now), 3_600)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-86_000), lastFailure: now, now: now), 3_600)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now.addingTimeInterval(-90_000),
                                            lastFailure: now.addingTimeInterval(-3_000), now: now), 600)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: nil, lastFailure: now.addingTimeInterval(-4_000), now: now), 0)
        // A success after the failure restores the daily cadence.
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: now, lastFailure: now.addingTimeInterval(-10), now: now), 86_400)
        XCTAssertEqual(UpdateSchedule.delay(lastCheck: nil, lastFailure: now, now: now, launch: true), 0)
    }

    @MainActor
    func testUpdaterPersistsOnlySuccessfulChecks() async throws {
        let suite = "UpdateTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: UpdateSchedule.automaticKey)
        let info: [String: Any] = ["CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "1",
                                   "MidframeReleaseRepository": "owner/distribution"]
        var fail = true
        let manifest = Data(self.manifest.utf8)
        let updater = AppUpdater(info: info, defaults: defaults) { url in
            XCTAssertEqual(url.absoluteString, "https://github.com/owner/distribution/releases/latest/download/latest.json")
            if fail { throw URLError(.notConnectedToInternet) }
            return manifest
        }
        XCTAssertTrue(updater.enabled)
        XCTAssertFalse(updater.automaticChecks)
        await updater.performCheck()
        XCTAssertNil(updater.lastCheck)
        XCTAssertNil(defaults.object(forKey: UpdateSchedule.key))
        XCTAssertNotNil(updater.lastFailure)
        guard case .failed = updater.phase else { return XCTFail("Expected failure") }

        fail = false
        await updater.performCheck()
        XCTAssertNotNil(updater.lastCheck)
        XCTAssertEqual(defaults.object(forKey: UpdateSchedule.key) as? Date, updater.lastCheck)
        XCTAssertNil(updater.lastFailure)
        XCTAssertEqual(updater.available?.version.string, "0.10.0")

        // Manual checks still work with automatic checks off; the setting persists.
        updater.automaticChecks = true
        XCTAssertEqual(defaults.object(forKey: UpdateSchedule.automaticKey) as? Bool, true)
        updater.automaticChecks = false
    }

    @MainActor
    func testUpdatesAreDisabledWithoutAReleaseRepository() async throws {
        let suite = "UpdateTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for repository in [nil, "", "  ", "not a repository"] as [String?] {
            var info: [String: Any] = ["CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "1"]
            info["MidframeReleaseRepository"] = repository
            let updater = AppUpdater(info: info, defaults: defaults) { _ in
                XCTFail("Disabled updater touched the network")
                return Data()
            }
            XCTAssertNil(updater.repository)
            XCTAssertFalse(updater.enabled)
            XCTAssertTrue(updater.automaticChecks)
            updater.schedule(launch: true)
            updater.check()
            await updater.performCheck()
            guard case .idle = updater.phase else { return XCTFail("Disabled updater changed phase") }
            XCTAssertNil(updater.lastFailure)
        }
    }

    func testDeveloperIDRequirementAddsNotarization() throws {
        let designated = try identifierRequirement("dev.midframe.Midframe")
        var text: CFString?
        let trust = try UpdateTrust(designated: designated, developerID: true)
        XCTAssertEqual(SecRequirementCopyString(trust.update, [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "identifier \"dev.midframe.Midframe\" and notarized")
        // Developer ID requirements contain `or`; the parentheses must keep `and notarized` global.
        var either: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString("identifier \"a\" or identifier \"b\"" as CFString, [], &either),
                       errSecSuccess)
        XCTAssertEqual(SecRequirementCopyString(try UpdateTrust.notarized(XCTUnwrap(either)), [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "(identifier a or identifier b) and notarized")
        let local = try UpdateTrust(designated: designated, developerID: false)
        XCTAssertEqual(SecRequirementCopyString(local.update, [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "identifier \"dev.midframe.Midframe\"")
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(UpdateInstaller.developerIDRequirement as CFString, [], &requirement),
                       errSecSuccess)
    }

    func testArchiveSizeIsCheckedBeforeExtraction() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let declared = try UpdateInstaller.unpackedSize(fixture.archive)
        XCTAssertGreaterThan(declared, 0)
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(fixture.archive, limit: declared - 1))
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(fixture.archive, entries: 1))
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(Data("not a zip archive at all, honestly".utf8)))
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(Data()))
    }

    // Exercise real ZIP extraction, macOS signature validation and APFS exchange
    // with a disposable fixture. No login keychain, network or running app needed.
    func testInstallValidatesIdentityAndRollsBackOnLaunchFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (app, release, trust, recovery) = (fixture.app, fixture.release, fixture.trust, fixture.recovery)
        let other = try identifierRequirement("dev.other.App")
        XCTAssertThrowsError(try UpdateInstaller.validate(fixture.update, version: release.version, requirement: other))
        XCTAssertThrowsError(try UpdateInstaller.validate(fixture.update, version: current, requirement: trust.base))

        // openApplication failed: swapped back immediately.
        do {
            try await UpdateInstaller.install(fixture.archive, release: release, at: app, current: current,
                                              trust: trust, recovery: recovery) {
                try UpdateInstaller.validate(app, version: release.version, requirement: trust.base)
                XCTAssertEqual(recovery.load()?.installed, "0.10.0")
                throw CancellationError()
            }
            XCTFail("Launch failed but the installer reported success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("restored"), error.localizedDescription)
        }
        try UpdateInstaller.validate(app, version: current, requirement: trust.base)
        XCTAssertNil(recovery.load())
        XCTAssertEqual(try fixture.stages(), [])

        // The new version starts, then exits without confirming: the old process swaps back.
        do {
            try await UpdateInstaller.install(fixture.archive, release: release, at: app, current: current,
                                              trust: trust, recovery: recovery) {
                XCTAssertEqual(recovery.launch(app: app, version: "0.10.0"), .track)
                return { true }
            }
            XCTFail("New version crashed but the installer reported success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("quit while starting"), error.localizedDescription)
        }
        try UpdateInstaller.validate(app, version: current, requirement: trust.base)
        XCTAssertNil(recovery.load())
        XCTAssertEqual(try fixture.stages(), [])
    }

    func testConfirmedLaunchDeletesBackupOnlyAfterOldProcessQuits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (app, release, trust, recovery) = (fixture.app, fixture.release, fixture.trust, fixture.recovery)
        try await UpdateInstaller.install(fixture.archive, release: release, at: app, current: current,
                                          trust: trust, recovery: recovery) {
            XCTAssertEqual(recovery.launch(app: app, version: "0.10.0"), .track)
            XCTAssertTrue(recovery.confirm())
            return { false }
        }
        try UpdateInstaller.validate(app, version: release.version, requirement: trust.base)
        let marker = try XCTUnwrap(recovery.load())
        XCTAssertTrue(marker.confirmed)
        XCTAssertEqual(marker.installer, getpid())
        // The previous bundle is kept while the old process may still be running.
        try UpdateInstaller.validate(marker.backup, version: current, requirement: trust.base)
        var running = recovery
        running.isAlive = { _ in true }
        XCTAssertFalse(running.finish())
        XCTAssertEqual(running.launch(app: app, version: "0.10.0"), .none)
        XCTAssertEqual(try fixture.stages().count, 1)
        XCTAssertTrue(recovery.finish())
        XCTAssertNil(recovery.load())
        XCTAssertEqual(try fixture.stages(), [])
    }

    func testUnconfirmedLaunchIsRestoredOnTheNextLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (app, release, trust, recovery) = (fixture.app, fixture.release, fixture.trust, fixture.recovery)
        // New instance keeps starting past the old process's wait, then dies.
        try await UpdateInstaller.install(fixture.archive, release: release, at: app, current: current,
                                          trust: trust, recovery: recovery, healthTimeout: 0.3) { { false } }
        XCTAssertEqual(recovery.load()?.launches, 0)
        XCTAssertEqual(recovery.launch(app: app, version: "0.10.0"), .track)
        XCTAssertEqual(recovery.load()?.launches, 1)
        // While the old process is alive, it owns the decision.
        var running = recovery
        running.isAlive = { _ in true }
        XCTAssertEqual(running.launch(app: app, version: "0.10.0"), .track)
        guard case .restore(let marker) = recovery.launch(app: app, version: "0.10.0") else {
            return XCTFail("Crash loop not detected")
        }
        XCTAssertThrowsError(try recovery.restore(marker, requirement: identifierRequirement("dev.other.App")))
        try recovery.restore(marker, requirement: trust.base)
        try UpdateInstaller.validate(app, version: current, requirement: trust.base)
        XCTAssertNil(recovery.load())
        // The failed build may still be quitting; only a later launch removes it.
        let stage = try XCTUnwrap(fixture.stages().first)
        UpdateRecovery.cleanStale(in: fixture.root, keeping: nil)
        XCTAssertEqual(try fixture.stages(), [stage])
        UpdateRecovery.cleanStale(in: fixture.root, keeping: nil, now: Date().addingTimeInterval(3_600))
        XCTAssertEqual(try fixture.stages(), [])
    }

    func testMarkerForOtherVersionsOrCopiesIsDiscardedSafely() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = fixture.root.appending(path: ".midframe-old/Midframe.app")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let marker = UpdateMarker(app: fixture.app, backup: backup, previous: "0.7.0", installed: "0.10.0",
                                  installer: 1, created: Date())
        let recovery = fixture.recovery
        // Another copy: left alone until abandoned.
        try recovery.save(marker)
        XCTAssertEqual(recovery.launch(app: fixture.root.appending(path: "Other.app"), version: "0.10.0"), .none)
        XCTAssertNotNil(recovery.load())
        XCTAssertEqual(recovery.launch(app: fixture.root.appending(path: "Other.app"), version: "0.10.0",
                                       now: Date().addingTimeInterval(8 * 86_400)), .none)
        XCTAssertNil(recovery.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        // A different version is installed (restored or reinstalled): drop the record and backup.
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try recovery.save(marker)
        XCTAssertEqual(recovery.launch(app: fixture.app, version: "0.7.0"), .none)
        XCTAssertNil(recovery.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertFalse(recovery.confirm())
    }

    func testStaleStagingFoldersAreRemoved() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let old = Date().addingTimeInterval(-3_600)
        for name in [".midframe-stale", ".midframe-recent", ".midframe-kept", "Midframe.app", ".other"] {
            try files.createDirectory(at: root.appending(path: "\(name)/inner"), withIntermediateDirectories: true)
            if name != ".midframe-recent" {
                try files.setAttributes([.modificationDate: old], ofItemAtPath: root.appending(path: name).path)
            }
        }
        try Data().write(to: root.appending(path: ".midframe-file"))
        try files.setAttributes([.modificationDate: old], ofItemAtPath: root.appending(path: ".midframe-file").path)
        UpdateRecovery.cleanStale(in: root, keeping: root.appending(path: ".midframe-kept"))
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: root.path)),
                       [".midframe-recent", ".midframe-kept", "Midframe.app", ".other", ".midframe-file"])
    }

    func testConfirmRejectsMismatchedVersionMarker() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let recovery = fixture.recovery
        let marker = UpdateMarker(app: fixture.app, backup: fixture.root.appending(path: ".midframe-old/Midframe.app"),
                                  previous: "0.7.0", installed: "0.10.0", installer: 1, launches: 1, created: Date())
        try recovery.save(marker)
        XCTAssertFalse(recovery.confirm(expectedVersion: "0.7.0"))
        XCTAssertEqual(recovery.load()?.confirmed, false)
        XCTAssertTrue(recovery.confirm(expectedVersion: "0.10.0"))
        XCTAssertEqual(recovery.load()?.confirmed, true)
    }

    @MainActor
    func testSilentVsManualCheckFailurePhase() async throws {
        let suite = "UpdateTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: UpdateSchedule.automaticKey)
        let info: [String: Any] = ["CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "1",
                                   "MidframeReleaseRepository": "owner/distribution"]
        var fail = true
        let manifest = Data(self.manifest.utf8)
        let updater = AppUpdater(info: info, defaults: defaults) { _ in
            if fail { throw URLError(.notConnectedToInternet) }
            return manifest
        }
        await updater.performCheck(manual: false)
        XCTAssertNotNil(updater.lastFailure)
        guard case .idle = updater.phase else { return XCTFail("Silent failure should keep .idle phase") }

        fail = false
        await updater.performCheck(manual: false)
        guard case .available = updater.phase else { return XCTFail("Expected .available phase") }

        fail = true
        await updater.performCheck(manual: false)
        XCTAssertNotNil(updater.lastFailure)
        guard case .available = updater.phase else { return XCTFail("Silent failure should preserve .available phase") }

        await updater.performCheck(manual: true)
        guard case .failed = updater.phase else { return XCTFail("Manual failure should set .failed phase") }

        updater.dismissError()
        guard case .available = updater.phase else { return XCTFail("dismissError should restore .available phase") }
    }

    @MainActor
    func testCancelInFlightCheck() async throws {
        let suite = "UpdateTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: UpdateSchedule.automaticKey)
        let info: [String: Any] = ["CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "1",
                                   "MidframeReleaseRepository": "owner/distribution"]
        let started = expectation(description: "fetch started")
        let updater = AppUpdater(info: info, defaults: defaults) { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(10))
            return Data()
        }
        updater.check()
        XCTAssertTrue(updater.busy)
        XCTAssertTrue(updater.canCancel)
        await fulfillment(of: [started], timeout: 2)
        updater.cancel()
        XCTAssertFalse(updater.busy)
        XCTAssertFalse(updater.canCancel)
        guard case .idle = updater.phase else { return XCTFail("Expected .idle after cancel") }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(updater.lastCheck)
        XCTAssertNil(updater.lastFailure)
        guard case .idle = updater.phase else { return XCTFail("Cancelled task should not overwrite phase") }
    }

    func testStreamingFileVerificationAndNonHTTPSRejection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let zipURL = fixture.root.appending(path: "streamed.zip")
        try fixture.archive.write(to: zipURL)
        XCTAssertNoThrow(try fixture.release.verify(fileAt: zipURL))

        var tampered = fixture.archive
        tampered[0] ^= 0xFF
        let tamperedURL = fixture.root.appending(path: "tampered.zip")
        try tampered.write(to: tamperedURL)
        XCTAssertThrowsError(try fixture.release.verify(fileAt: tamperedURL))

        let shortURL = fixture.root.appending(path: "short.zip")
        try fixture.archive.prefix(max(0, fixture.archive.count - 1)).write(to: shortURL)
        XCTAssertThrowsError(try fixture.release.verify(fileAt: shortURL))

        let dataSize = try UpdateInstaller.unpackedSize(fixture.archive)
        let fileSize = try UpdateInstaller.unpackedSize(fileAt: zipURL)
        XCTAssertEqual(dataSize, fileSize)
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(fileAt: zipURL, limit: fileSize - 1))
        XCTAssertThrowsError(try UpdateInstaller.unpackedSize(fileAt: zipURL, entries: 1))

        do {
            _ = try await UpdateDownload.fetchToFile(URL(string: "http://example.invalid")!, limit: 1024)
            XCTFail("Accepted HTTP for fetchToFile")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .secureConnectionFailed)
        }
    }

    func testArchiveRejectsMultiDiskAndZIP64() throws {
        func makeSyntheticZip(diskNumber: UInt16 = 0, cdDisk: UInt16 = 0,
                              diskEntries: UInt16 = 1, totalEntries: UInt16 = 1,
                              cdCompressed: UInt32 = 10, cdUncompressed: UInt32 = 20,
                              eocdCDSize: UInt32? = nil, eocdCDOffset: UInt32? = nil) -> Data {
            var cd = Data(repeating: 0, count: 46)
            func put16(_ data: inout Data, _ offset: Int, _ value: UInt16) {
                data[offset] = UInt8(value & 0xFF)
                data[offset + 1] = UInt8((value >> 8) & 0xFF)
            }
            func put32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
                data[offset] = UInt8(value & 0xFF)
                data[offset + 1] = UInt8((value >> 8) & 0xFF)
                data[offset + 2] = UInt8((value >> 16) & 0xFF)
                data[offset + 3] = UInt8((value >> 24) & 0xFF)
            }
            put32(&cd, 0, 0x0201_4b50)
            put32(&cd, 20, cdCompressed)
            put32(&cd, 24, cdUncompressed)

            var eocd = Data(repeating: 0, count: 22)
            put32(&eocd, 0, 0x0605_4b50)
            put16(&eocd, 4, diskNumber)
            put16(&eocd, 6, cdDisk)
            put16(&eocd, 8, diskEntries)
            put16(&eocd, 10, totalEntries)
            put32(&eocd, 12, eocdCDSize ?? UInt32(cd.count))
            put32(&eocd, 16, eocdCDOffset ?? 0)
            return cd + eocd
        }

        let valid = makeSyntheticZip()
        XCTAssertEqual(try UpdateInstaller.unpackedSize(valid), 20)

        let invalidCases: [Data] = [
            makeSyntheticZip(diskNumber: 1),
            makeSyntheticZip(cdDisk: 1),
            makeSyntheticZip(diskEntries: 0, totalEntries: 1),
            makeSyntheticZip(diskEntries: 0xFFFF, totalEntries: 0xFFFF),
            makeSyntheticZip(cdCompressed: 0xFFFF_FFFF),
            makeSyntheticZip(cdUncompressed: 0xFFFF_FFFF),
            makeSyntheticZip(eocdCDSize: 0xFFFF_FFFF),
            makeSyntheticZip(eocdCDOffset: 0xFFFF_FFFF),
        ]
        let files = FileManager.default
        let tempDir = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: tempDir) }
        for (index, data) in invalidCases.enumerated() {
            XCTAssertThrowsError(try UpdateInstaller.unpackedSize(data), "case \(index) Data")
            let url = tempDir.appending(path: "bad-\(index).zip")
            try data.write(to: url)
            XCTAssertThrowsError(try UpdateInstaller.unpackedSize(fileAt: url), "case \(index) file")
        }
    }

    func testVerifyExtractedContentsEnforcesSizeAndEntryLimits() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root.appending(path: "Midframe.app"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try Data(repeating: 0x41, count: 60).write(to: root.appending(path: "Midframe.app/a.bin"))
        try Data(repeating: 0x42, count: 50).write(to: root.appending(path: "Midframe.app/b.bin"))
        XCTAssertNoThrow(try UpdateInstaller.verifyExtractedContents(in: root, limit: 110, entries: 3))
        XCTAssertThrowsError(try UpdateInstaller.verifyExtractedContents(in: root, limit: 109, entries: 10))
        XCTAssertThrowsError(try UpdateInstaller.verifyExtractedContents(in: root, limit: 1000, entries: 2))
    }

    /// A signed 0.7.0 install plus a signed 0.10.0 update archive in a temp folder.
    private struct Fixture {
        let root: URL
        let app: URL
        let update: URL
        let archive: Data
        let release: UpdateRelease
        let trust: UpdateTrust
        let recovery: UpdateRecovery

        init() throws {
            let files = FileManager.default
            root = files.temporaryDirectory.appending(path: UUID().uuidString)
            app = root.appending(path: "Installed.app")
            update = root.appending(path: "Midframe.app")
            let binary = update.appending(path: "Contents/MacOS/Midframe")
            try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: URL(filePath: "/usr/bin/true"), to: binary)
            var info = ["CFBundleIdentifier": "dev.midframe.Midframe", "CFBundleExecutable": "Midframe",
                        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "0.10.0", "CFBundleVersion": "1"]
            try PropertyListEncoder().encode(info).write(to: update.appending(path: "Contents/Info.plist"))
            let zip = root.appending(path: "update.zip")
            try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", update.path])
            try Self.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", update.path, zip.path])
            archive = try Data(contentsOf: zip)
            try files.removeItem(at: zip)
            release = UpdateRelease(version: ReleaseVersion("0.10.0")!, notes: "",
                                    url: URL(string: "https://example.invalid")!, size: archive.count,
                                    digest: SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined())
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString("identifier \"dev.midframe.Midframe\"" as CFString, [], &requirement)
                    == errSecSuccess, let requirement else { throw UpdateError("requirement") }
            trust = try UpdateTrust(designated: requirement, developerID: false)
            try files.copyItem(at: update, to: app)
            info["CFBundleShortVersionString"] = "0.7.0"
            try PropertyListEncoder().encode(info).write(to: app.appending(path: "Contents/Info.plist"))
            try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            recovery = UpdateRecovery(file: root.appending(path: "support/pending-update.json"), isAlive: { _ in false })
        }

        func stages() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".midframe-") }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        static func run(_ path: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(filePath: path)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw UpdateError("\(path) failed") }
        }
    }

    private func identifierRequirement(_ identifier: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        let source = "identifier \"\(identifier)\""
        XCTAssertEqual(SecRequirementCreateWithString(source as CFString, [], &requirement), errSecSuccess)
        return try XCTUnwrap(requirement)
    }
}
