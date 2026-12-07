import Foundation
import IOKit.ps

struct PowerState: Equatable, Sendable {
    let thermalState: ProcessInfo.ThermalState
    let isLowPowerMode: Bool
    let onBattery: Bool

    var allowANEKeepWarm: Bool { PowerMonitor.Policy.allowANEKeepWarm(self) }
    var preferClassicForEfficiency: Bool { PowerMonitor.Policy.preferClassicForEfficiency(self) }
    var statusBadge: String? { PowerMonitor.Policy.statusBadge(self) }
}

// The lock guards mutable state after initialization.
final class PowerMonitor: @unchecked Sendable {
    typealias Snapshot = PowerState

    enum Policy {
        static func allowANEKeepWarm(_ state: Snapshot) -> Bool {
            !state.onBattery && !state.isLowPowerMode
                && state.thermalState.rawValue <= ProcessInfo.ThermalState.fair.rawValue
        }

        static func preferClassicForEfficiency(_ state: Snapshot) -> Bool {
            state.isLowPowerMode || isThermallyConstrained(state)
        }

        static func statusBadge(_ state: Snapshot) -> String? {
            if isThermallyConstrained(state) { return "Thermal" }
            return state.isLowPowerMode ? "Low Power" : nil
        }

        private static func isThermallyConstrained(_ state: Snapshot) -> Bool {
            state.thermalState == .serious || state.thermalState == .critical
        }
    }

    private final class PowerSourceContext: @unchecked Sendable {
        private(set) weak var monitor: PowerMonitor?

        init(monitor: PowerMonitor) {
            self.monitor = monitor
        }
    }

    private let lock = NSLock()
    private var snapshot = readState()
    private var changeHandler: ((Snapshot) -> Void)?
    private var changeHandlerGeneration = 0
    private var observers: [NSObjectProtocol] = []
    private var powerSource: (source: CFRunLoopSource, context: PowerSourceContext)?
    private var stopped = false

    var current: Snapshot { lock.withLock { snapshot } }

    /// Receives changed snapshots on the main queue.
    var onChange: ((Snapshot) -> Void)? {
        get { lock.withLock { changeHandler } }
        set {
            let previous = lock.withLock { () -> ((Snapshot) -> Void)? in
                guard !stopped else { return nil }
                let previous = changeHandler
                changeHandler = newValue
                changeHandlerGeneration &+= 1
                return previous
            }
            withExtendedLifetime(previous) {}
        }
    }

    init() {
        let center = NotificationCenter.default
        observers = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.refresh()
            }
        }

        let context = PowerSourceContext(monitor: self)
        if let source = IOPSNotificationCreateRunLoopSource({ pointer in
            guard let pointer else { return }
            let context = Unmanaged<PowerSourceContext>.fromOpaque(pointer).takeUnretainedValue()
            context.monitor?.refresh()
        }, Unmanaged.passUnretained(context).toOpaque())?.takeRetainedValue() {
            powerSource = (source, context)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        refresh()
    }

    deinit { stop() }

    func refresh() {
        let next = Self.readState()
        lock.withLock {
            guard !stopped else { return }
            guard next != snapshot else { return }
            snapshot = next
            guard changeHandler != nil else { return }
            let generation = changeHandlerGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let handler = self.lock.withLock {
                    self.changeHandlerGeneration == generation ? self.changeHandler : nil
                }
                handler?(next)
            }
        }
    }

    func stop() {
        let (observers, powerSource, handler) = lock.withLock {
            stopped = true
            let registrations = (self.observers, self.powerSource, changeHandler)
            self.observers = []
            self.powerSource = nil
            changeHandler = nil
            return registrations
        }

        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let powerSource {
            CFRunLoopSourceInvalidate(powerSource.source)
            // Keep the C callback context alive until an in-flight main run-loop callback returns.
            DispatchQueue.main.async { [context = powerSource.context] in
                withExtendedLifetime(context) {}
            }
        }
        withExtendedLifetime(handler) {}
    }

    private static func readState() -> Snapshot {
        let process = ProcessInfo.processInfo
        return Snapshot(thermalState: process.thermalState, isLowPowerMode: process.isLowPowerModeEnabled,
                        onBattery: isOnBattery())
    }

    private static func isOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPSBatteryPowerValue
    }
}
