import Carbon.HIToolbox
import Foundation
import XCTest
@testable import Midframe

final class Wave5Tests: XCTestCase {
    func testLoadDumpsSortsAndReadsMetadataAndAvailableImages() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let newest = directory.appendingPathComponent("pair_20261207_000100_000", isDirectory: true)
        let older = directory.appendingPathComponent("pair_20261207_000000_000", isDirectory: true)
        let halfWritten = directory.appendingPathComponent("pair_20261207_000200_000", isDirectory: true)
        let newerLegacy = directory.appendingPathComponent("legacy-a", isDirectory: true)
        let olderLegacy = directory.appendingPathComponent("legacy-z", isDirectory: true)
        let unrelated = directory.appendingPathComponent("unrelated", isDirectory: true)
        let nested = unrelated.appendingPathComponent("nested", isDirectory: true)
        for folder in [newest, older, halfWritten, newerLegacy, olderLegacy, nested] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6XwGAAJoAZSQz9+UAAAAAElFTkSuQmCC"
        ))
        let imageNames = ["generated.png", "A.png", "B.png", "branch.png", "flow.png", "kind.png"]
        for name in imageNames {
            try png.write(to: newest.appendingPathComponent(name))
        }
        try png.write(to: older.appendingPathComponent("A.png"))
        try png.write(to: halfWritten.appendingPathComponent("A.png"))
        for folder in [older, newerLegacy, olderLegacy, nested] {
            try png.write(to: folder.appendingPathComponent("generated.png"))
        }

        let metadata = FrameDump.Metadata(width: 1, height: 1, t: 0.25, content: "games", engine: "classic",
                                          globalMotion: [[1, 2], [3, 4]], isCut: false, stats: "Sample stats",
                                          timestamp: "2026-12-07T00:00:00.000Z")
        try JSONEncoder().encode(metadata).write(to: newest.appendingPathComponent("meta.json"))
        let olderMetadataURL = older.appendingPathComponent("meta.json")
        try Data("{".utf8).write(to: olderMetadataURL)

        let oldDate = Date(timeIntervalSince1970: 1_800_000_000)
        let newDate = oldDate.addingTimeInterval(60)
        let newerLegacyDate = oldDate.addingTimeInterval(-60)
        let olderLegacyDate = oldDate.addingTimeInterval(-120)
        let earlyModification = newDate.addingTimeInterval(60)
        let lateModification = newDate.addingTimeInterval(120)
        // A copied pair can have a newer creation date, and Finder can update either folder's mtime.
        for (folder, creation, modification) in [
            (newest, oldDate, earlyModification), (older, newDate, lateModification),
            (newerLegacy, newerLegacyDate, earlyModification), (olderLegacy, olderLegacyDate, lateModification)
        ] {
            try files.setAttributes([.creationDate: creation, .modificationDate: modification],
                                    ofItemAtPath: folder.path)
        }

        let dumps = FrameDumpEntry.loadDumps(in: directory)
        XCTAssertEqual(dumps.map(\.folderName), [newest, older, newerLegacy, olderLegacy].map(\.lastPathComponent))
        XCTAssertEqual(dumps.map(\.createdAt), [oldDate, newDate, newerLegacyDate, olderLegacyDate])
        let first = try XCTUnwrap(dumps.first)
        XCTAssertEqual(first.id.path, newest.path)
        XCTAssertEqual(first.engine, "classic")
        XCTAssertEqual(first.content, "games")
        XCTAssertEqual(first.t, 0.25)
        XCTAssertEqual(first.statsLine, "Sample stats")
        XCTAssertEqual(first.globalMotionCount, 2)
        XCTAssertEqual(
            [first.generatedURL, first.aURL, first.bURL, first.branchURL, first.flowURL, first.kindURL]
                .compactMap { $0?.lastPathComponent },
            imageNames
        )

        let second = try XCTUnwrap(dumps.first { $0.id.path == older.path })
        XCTAssertNil(second.content)
        XCTAssertNil(second.engine)
        XCTAssertNil(second.t)
        XCTAssertNil(second.statsLine)
        XCTAssertEqual(second.globalMotionCount, 0)
        XCTAssertEqual(second.generatedURL?.lastPathComponent, "generated.png")
        XCTAssertEqual(second.aURL?.lastPathComponent, "A.png")
        XCTAssertNil(second.bURL)

        try files.removeItem(at: olderMetadataURL)
        let missing = try XCTUnwrap(FrameDumpEntry.loadDumps(in: directory).first { $0.id.path == older.path })
        XCTAssertNil(missing.engine)
        XCTAssertEqual(missing.globalMotionCount, 0)

        try Data(#"{"engine":"neural","t":"invalid"}"#.utf8).write(to: olderMetadataURL)
        let partial = try XCTUnwrap(FrameDumpEntry.loadDumps(in: directory).first { $0.id.path == older.path })
        XCTAssertEqual(partial.engine, "neural")
        XCTAssertNil(partial.content)
        XCTAssertNil(partial.t)
    }

    func testLoadDumpsRechecksImagesWithoutFollowingSymlinks() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("pair_01", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let generated = folder.appendingPathComponent("generated.png")
        let frame = folder.appendingPathComponent("A.png")
        try Data().write(to: generated)
        try files.createSymbolicLink(at: root.appendingPathComponent("pair_02"), withDestinationURL: folder)
        try files.createSymbolicLink(at: frame, withDestinationURL: generated)
        try files.createDirectory(at: folder.appendingPathComponent("B.png"), withIntermediateDirectories: false)

        let dumps = FrameDumpEntry.loadDumps(in: root)
        XCTAssertEqual(dumps.map(\.folderName), ["pair_01"])
        let dump = try XCTUnwrap(dumps.first)
        XCTAssertNil(dump.aURL)
        XCTAssertNil(dump.bURL)

        try files.removeItem(at: frame)
        try Data().write(to: frame)
        XCTAssertEqual(FrameDumpEntry.loadDumps(in: root).first?.aURL?.lastPathComponent, "A.png")

        try files.removeItem(at: generated)
        try files.createSymbolicLink(at: generated, withDestinationURL: frame)
        XCTAssertTrue(FrameDumpEntry.loadDumps(in: root).isEmpty)
    }

    @MainActor
    func testDumpShortcutPersistsClearsAndRejectsConflicts() throws {
        let suite = "MidframeTests.Wave5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults)
        XCTAssertNil(model.dumpShortcut)
        XCTAssertFalse(model.setDumpShortcut(model.startStopShortcut))
        XCTAssertNotNil(model.shortcutConflictMessage)
        XCTAssertFalse(model.setDumpShortcut(try XCTUnwrap(model.toggleHUDShortcut)))
        XCTAssertNil(model.dumpShortcut)

        let shortcut = KeyShortcut(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey))
        XCTAssertTrue(model.setDumpShortcut(shortcut))
        XCTAssertNil(model.shortcutConflictMessage)
        XCTAssertEqual(AppModel(defaults: defaults).dumpShortcut, shortcut)
        XCTAssertFalse(model.setStartStopShortcut(shortcut))
        XCTAssertFalse(model.setToggleHUDShortcut(shortcut))
        XCTAssertEqual(model.dumpShortcut, shortcut)

        XCTAssertTrue(model.setToggleHUDShortcut(nil))
        XCTAssertTrue(model.setDumpShortcut(nil))
        XCTAssertNil(AppModel(defaults: defaults).dumpShortcut)
        XCTAssertNil(defaults.object(forKey: "midframe.shortcut.dump"))

        XCTAssertTrue(model.setDumpShortcut(.defaultToggleHUD))
        model.resetShortcuts()
        XCTAssertNil(model.dumpShortcut)
        XCTAssertEqual(model.toggleHUDShortcut, .defaultToggleHUD)
    }

    @MainActor
    func testLaunchClearsSavedDumpShortcutConflictingWithToggle() throws {
        let suite = "MidframeTests.Wave5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let key = "midframe.shortcut.dump"
        defaults.set(try JSONEncoder().encode(KeyShortcut.defaultStartStop), forKey: key)

        let model = AppModel(defaults: defaults)
        XCTAssertEqual(model.startStopShortcut, .defaultStartStop)
        XCTAssertNil(model.dumpShortcut)
        XCTAssertNil(defaults.object(forKey: key))
    }
}
