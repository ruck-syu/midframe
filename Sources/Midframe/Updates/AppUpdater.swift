import AppKit

@MainActor
final class AppUpdater: ObservableObject {
    enum Phase {
        case idle, checking, current, available, downloading(Int), installing, failed(String)
    }

    let current: ReleaseVersion?
    let build: String?
    /// Nil when the build has no (valid) MidframeReleaseRepository. Updates are
    /// then disabled entirely and nothing touches the network.
    let repository: ReleaseRepository?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var available: UpdateRelease?
    /// Last *successful* check.
    @Published private(set) var lastCheck: Date?
    @Published private(set) var rollbackNotice: String?
    @Published var automaticChecks: Bool {
        didSet {
            defaults.set(automaticChecks, forKey: UpdateSchedule.automaticKey)
            schedule()
        }
    }
    private(set) var lastFailure: Date?
    /// Stops frame generation and opens the swapped app. Returns a probe that
    /// reports whether the new instance has exited.
    var relaunch: UpdateInstaller.Relaunch?
    /// Restarts what `relaunch` stopped when the update is abandoned or rolled back.
    var resume: (@MainActor () -> Void)?
    private let defaults: UserDefaults
    private let fetchManifest: (URL) async throws -> Data
    private var timer: Timer?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?
    private var confirmTimer: Timer?
    private var tracking = false
    private var activeTask: Task<Void, Never>?
    private var activeTaskID: UUID?

    init(info: [String: Any]? = Bundle.main.infoDictionary, defaults: UserDefaults = .standard,
         fetch: @escaping (URL) async throws -> Data = { try await UpdateDownload.fetch($0, limit: 2 * 1024 * 1024) }) {
        current = (info?["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init)
        build = info?["CFBundleVersion"] as? String
        repository = (info?["MidframeReleaseRepository"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(ReleaseRepository.init)
        self.defaults = defaults
        fetchManifest = fetch
        lastCheck = defaults.object(forKey: UpdateSchedule.key) as? Date
        automaticChecks = defaults.object(forKey: UpdateSchedule.automaticKey) as? Bool ?? true
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// False for unversioned builds and builds without a release repository.
    var enabled: Bool { current != nil && repository != nil }

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    var canCancel: Bool {
        switch phase {
        case .checking, .downloading: true
        default: false
        }
    }

    private var restoredPhase: Phase {
        available != nil ? .available : (lastCheck != nil ? .current : .idle)
    }

    func cancel() {
        guard canCancel else { return }
        let task = activeTask
        activeTask = nil
        activeTaskID = nil
        phase = restoredPhase
        task?.cancel()
    }

    func dismissError() {
        if case .failed = phase {
            phase = restoredPhase
        }
    }

    func dismissRollbackNotice() {
        rollbackNotice = nil
    }

    func schedule(launch: Bool = false) {
        timer?.invalidate()
        timer = nil
        guard enabled, automaticChecks else { return }
        if wakeObserver == nil {
            // Timers do not advance during sleep; re-evaluate the due date on wake.
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
        }
        let delay = UpdateSchedule.delay(lastCheck: lastCheck, lastFailure: lastFailure, now: Date(), launch: launch)
        if delay == 0 && !busy {
            check(manual: false)
        } else {
            timer = Timer.scheduledTimer(withTimeInterval: max(60, delay), repeats: false) { [weak self] _ in
                Task { @MainActor in self?.schedule() }
            }
        }
    }

    func check(manual: Bool = true) {
        guard !busy, enabled else { return }
        phase = .checking
        let id = UUID()
        activeTaskID = id
        activeTask = Task { [weak self] in
            await self?.runCheck(id: id, manual: manual)
        }
    }

    func performCheck(manual: Bool = true) async {
        guard !busy, enabled else { return }
        phase = .checking
        let id = UUID()
        activeTaskID = id
        await runCheck(id: id, manual: manual)
    }

    private func runCheck(id: UUID, manual: Bool) async {
        guard let current, let repository else {
            if activeTaskID == id {
                activeTask = nil
                activeTaskID = nil
                phase = restoredPhase
            }
            return
        }
        defer {
            if activeTaskID == id {
                activeTask = nil
                activeTaskID = nil
            }
        }
        do {
            let manifest = try await fetchManifest(repository.latest)
            guard activeTaskID == id, !Task.isCancelled else { return }
            available = try UpdateRelease.parse(manifest, repository: repository, current: current)
            phase = available == nil ? .current : .available
            let now = Date()
            lastCheck = now
            lastFailure = nil
            defaults.set(now, forKey: UpdateSchedule.key)
        } catch is CancellationError {
            guard activeTaskID == id else { return }
            phase = restoredPhase
        } catch {
            guard activeTaskID == id, !Task.isCancelled else { return }
            lastFailure = Date()
            phase = manual ? .failed(error.localizedDescription) : restoredPhase
        }
        if activeTaskID == id, !Task.isCancelled {
            schedule()
        }
    }

    func install() {
        guard !busy, let current, let release = available, let relaunch else { return }
        // Prevent a prior version's 10 s timer from confirming the newly installed version.
        tracking = false
        confirmTimer?.invalidate()
        confirmTimer = nil
        phase = .downloading(0)
        let id = UUID()
        activeTaskID = id
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskID == id {
                    self.activeTask = nil
                    self.activeTaskID = nil
                }
            }
            var stopped = false
            var archiveURL: URL?
            defer {
                if let archiveURL { try? FileManager.default.removeItem(at: archiveURL) }
            }
            do {
                let app = Bundle.main.bundleURL
                let trust = try UpdateInstaller.preflight(app)
                let downloaded = try await UpdateDownload.fetchToFile(release.url, limit: release.size) { [weak self] count in
                    Task { @MainActor in
                        guard let self, self.activeTaskID == id,
                              case .downloading(let previous) = self.phase, count > previous else { return }
                        self.phase = .downloading(count)
                    }
                }
                archiveURL = downloaded
                guard self.activeTaskID == id, !Task.isCancelled else { return }
                self.phase = .installing
                try await UpdateInstaller.install(archiveAt: downloaded, release: release, at: app, current: current, trust: trust) {
                    stopped = true
                    return try await relaunch()
                }
                NSApp.terminate(nil)
            } catch is CancellationError {
                if stopped { self.resume?() }
                if self.activeTaskID == id { self.phase = self.restoredPhase }
            } catch {
                if stopped { self.resume?() }
                if self.activeTaskID == id, !Task.isCancelled {
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: Rollback

    /// Run first thing at launch. Returns true when the previous version was
    /// restored and this process is about to quit.
    func recoverAtLaunch(recovery: UpdateRecovery = .shared) -> Bool {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return false }
        let parent = app.deletingLastPathComponent()
        switch recovery.launch(app: app, version: current?.string) {
        case .none:
            UpdateRecovery.cleanStale(in: parent, keeping: recovery.load()?.backup.deletingLastPathComponent())
            return false
        case .track:
            UpdateRecovery.cleanStale(in: parent, keeping: recovery.load()?.backup.deletingLastPathComponent())
            tracking = true
            confirmTimer = Timer.scheduledTimer(withTimeInterval: UpdateRecovery.healthyLaunch, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.confirmLaunch(recovery: recovery) }
            }
            return false
        case .restore(let marker):
            // Do not clean stale folders here: after restore swaps the apps and
            // removes the marker, the folder holds the currently running broken bundle.
            do {
                try recovery.restore(marker, requirement: UpdateInstaller.preflight(app).base)
            } catch {
                NSLog("Midframe: couldn't restore the previous version: \(error.localizedDescription)")
                rollbackNotice = "Midframe couldn’t restore version \(marker.previous): \(error.localizedDescription)"
                if !FileManager.default.fileExists(atPath: marker.backup.path) {
                    recovery.remove()
                }
                return false
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { [weak self] _, error in
                DispatchQueue.main.async {
                    if let error {
                        NSLog("Midframe: couldn't relaunch restored version: \(error.localizedDescription)")
                        self?.rollbackNotice = "Midframe restored version \(marker.previous), but couldn’t relaunch it automatically: \(error.localizedDescription)"
                    } else {
                        NSApp.terminate(nil)
                    }
                }
            }
            return true
        }
    }

    /// Mark this launch healthy, then delete the backup once the old process has quit.
    func confirmLaunch(recovery: UpdateRecovery = .shared) {
        guard tracking else { return }
        tracking = false
        confirmTimer?.invalidate()
        confirmTimer = nil
        guard recovery.confirm(expectedVersion: current?.string) else { return }
        guard !recovery.finish() else { return }
        var attempts = 0
        confirmTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            attempts += 1
            // Otherwise the next launch finishes the cleanup.
            if recovery.finish() || attempts >= 120 { timer.invalidate() }
        }
    }
}
