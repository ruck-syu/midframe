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
    private var wakeObserver: NSObjectProtocol?
    private var confirmTimer: Timer?
    private var tracking = false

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

    /// False for unversioned builds and builds without a release repository.
    var enabled: Bool { current != nil && repository != nil }

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .installing: true
        default: false
        }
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
            check()
        } else {
            timer = Timer.scheduledTimer(withTimeInterval: max(60, delay), repeats: false) { [weak self] _ in
                Task { @MainActor in self?.schedule() }
            }
        }
    }

    func check() {
        guard !busy, enabled else { return }
        phase = .checking
        Task { await performCheck() }
    }

    func performCheck() async {
        guard let current, let repository else { return }
        phase = .checking
        do {
            let manifest = try await fetchManifest(repository.latest)
            available = try UpdateRelease.parse(manifest, repository: repository, current: current)
            phase = available == nil ? .current : .available
            let now = Date()
            lastCheck = now
            lastFailure = nil
            defaults.set(now, forKey: UpdateSchedule.key)
        } catch {
            lastFailure = Date()
            phase = .failed(error.localizedDescription)
        }
        schedule()
    }

    func install() {
        guard !busy, let current, let release = available, let relaunch else { return }
        phase = .downloading(0)
        Task { [self] in
            var stopped = false
            do {
                let app = Bundle.main.bundleURL
                let trust = try UpdateInstaller.preflight(app)
                let archive = try await UpdateDownload.fetch(release.url, limit: release.size) { [weak self] count in
                    Task { @MainActor in
                        guard let self, case .downloading(let previous) = self.phase, count > previous else { return }
                        self.phase = .downloading(count)
                    }
                }
                phase = .installing
                try await UpdateInstaller.install(archive, release: release, at: app, current: current, trust: trust) {
                    stopped = true
                    return try await relaunch()
                }
                NSApp.terminate(nil)
            } catch {
                if stopped { resume?() }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Rollback

    /// Run first thing at launch. Returns true when the previous version was
    /// restored and this process is about to quit.
    func recoverAtLaunch(recovery: UpdateRecovery = .shared) -> Bool {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return false }
        defer { UpdateRecovery.cleanStale(in: app.deletingLastPathComponent(),
                                          keeping: recovery.load()?.backup.deletingLastPathComponent()) }
        switch recovery.launch(app: app, version: current?.string) {
        case .none:
            return false
        case .track:
            tracking = true
            confirmTimer = Timer.scheduledTimer(withTimeInterval: UpdateRecovery.healthyLaunch, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.confirmLaunch(recovery: recovery) }
            }
            return false
        case .restore(let marker):
            do {
                try recovery.restore(marker, requirement: UpdateInstaller.preflight(app).base)
            } catch {
                NSLog("Midframe: couldn't restore the previous version: \(error.localizedDescription)")
                recovery.remove()
                return false
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return true
        }
    }

    /// Mark this launch healthy, then delete the backup once the old process has quit.
    func confirmLaunch(recovery: UpdateRecovery = .shared) {
        guard tracking else { return }
        tracking = false
        confirmTimer?.invalidate()
        recovery.confirm()
        guard !recovery.finish() else { return }
        var attempts = 0
        confirmTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            attempts += 1
            // Otherwise the next launch finishes the cleanup.
            if recovery.finish() || attempts >= 120 { timer.invalidate() }
        }
    }
}
