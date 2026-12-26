import AppKit

/// Written by the old process right before it swaps the apps. The previous
/// bundle stays in its private `.midframe-*` folder next to the app until the
/// new version confirms a healthy launch.
struct UpdateMarker: Codable, Equatable {
    var app: URL
    /// The previous Midframe.app, inside its private sibling folder.
    var backup: URL
    var previous: String
    var installed: String
    /// The old process. Its bundle (the backup) is never deleted while it runs.
    var installer: Int32
    /// Launches of the new version that have started without confirming.
    var launches = 0
    var confirmed = false
    var created: Date
}

/// Rollback state machine:
///
///     install ─ save marker ─ swap ─ relaunch ─┬─ new confirms (healthy 10 s or clean quit) ─ old quits
///                                               │      └─ new deletes the backup once the old process is gone
///                                               ├─ new exits unconfirmed while old waits ─ old swaps back, keeps running
///                                               └─ old stops waiting (30 s) ─ next launch of the new version that
///                                                  finds an unconfirmed earlier launch swaps back and relaunches
struct UpdateRecovery {
    let file: URL
    var isAlive: (Int32) -> Bool = UpdateRecovery.isMidframeProcess

    enum LaunchAction: Equatable {
        case none, track, restore(UpdateMarker)
    }

    static let shared = UpdateRecovery(file: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Midframe/pending-update.json"))
    static let healthyLaunch: TimeInterval = 10
    static let staleAge: TimeInterval = 10 * 60
    private static let abandonAge: TimeInterval = 7 * 24 * 60 * 60

    func load() -> UpdateMarker? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(UpdateMarker.self, from: data)
    }

    func save(_ marker: UpdateMarker) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(marker).write(to: file, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: file)
    }

    /// Run once, early, on every launch.
    func launch(app: URL, version: String?, now: Date = Date()) -> LaunchAction {
        guard var marker = load() else { return .none }
        let installerGone = !isAlive(marker.installer)
        guard marker.app.standardizedFileURL.path == app.standardizedFileURL.path else {
            // Another copy of Midframe owns this marker.
            if installerGone, now.timeIntervalSince(marker.created) > Self.abandonAge { discard(marker) }
            return .none
        }
        if marker.confirmed || version != marker.installed {
            // Confirmed, or a different version is installed (restored or reinstalled by hand).
            if installerGone { discard(marker) }
            return .none
        }
        // The old process is still watching this launch and handles a failure itself.
        if marker.launches >= 1, installerGone { return .restore(marker) }
        marker.launches += 1
        try? save(marker)
        return .track
    }

    /// Called by the new version after a healthy period or on a clean quit.
    @discardableResult
    func confirm(expectedVersion: String? = nil) -> Bool {
        guard var marker = load(), !marker.confirmed, marker.launches > 0 else { return false }
        if let expectedVersion, marker.installed != expectedVersion { return false }
        marker.confirmed = true
        try? save(marker)
        return true
    }

    /// Delete the backup once confirmed and the old process has exited.
    /// Returns true when nothing is left to do.
    @discardableResult
    func finish() -> Bool {
        guard let marker = load() else { return true }
        guard marker.confirmed, !isAlive(marker.installer) else { return false }
        discard(marker)
        return true
    }

    /// Swap the previous version back in. The failed build is left in the
    /// private folder because it is the running process; stale cleanup removes it later.
    func restore(_ marker: UpdateMarker, requirement: SecRequirement) throws {
        guard let previous = ReleaseVersion(marker.previous) else { throw UpdateError("Invalid rollback record.") }
        try UpdateInstaller.validate(marker.backup, version: previous, requirement: requirement)
        try UpdateInstaller.exchange(marker.app, marker.backup)
        try? FileManager.default.setAttributes([.modificationDate: Date()],
                                               ofItemAtPath: marker.backup.deletingLastPathComponent().path)
        remove()
    }

    private func discard(_ marker: UpdateMarker) {
        let folder = marker.backup.deletingLastPathComponent()
        if folder.lastPathComponent.hasPrefix(UpdateInstaller.stagePrefix),
           let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isDirectory == true, values.isSymbolicLink != true {
            try? FileManager.default.removeItem(at: folder)
        }
        remove()
    }

    /// Remove leftover private folders from interrupted installs and old
    /// rollbacks. Recent folders may belong to a process that is still
    /// quitting, so they wait for a later launch.
    static func cleanStale(in folder: URL, keeping: URL?, now: Date = Date(), minimumAge: TimeInterval = staleAge) {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey])
        else { return }
        let kept = keeping?.standardizedFileURL.path
        for entry in entries where entry.lastPathComponent.hasPrefix(UpdateInstaller.stagePrefix) {
            guard entry.standardizedFileURL.path != kept,
                  let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  now.timeIntervalSince(values.contentModificationDate ?? .distantPast) >= minimumAge else { continue }
            try? files.removeItem(at: entry)
        }
    }

    static func isMidframeProcess(_ pid: Int32) -> Bool {
        guard pid > 0, pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated && app.bundleIdentifier == UpdateInstaller.bundleIdentifier
    }
}
