import Foundation
import IOKit.ps

/// Watches the things that should make a wallpaper back off: battery power,
/// Low Power Mode and thermal pressure.
@MainActor
final class PowerMonitor {
    private(set) var onBattery = false
    var onChange: (() -> Void)?

    var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    var thermallyConstrained: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    private var runLoopSource: CFRunLoopSource?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard runLoopSource == nil else { return }
        refreshPowerSource()

        // IOKit calls back on the run loop we attach the source to (main).
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                monitor.refreshPowerSource()
                monitor.onChange?()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        }

        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.onChange?() }
            })
        }
    }

    private func refreshPowerSource() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue()
        else {
            onBattery = false
            return
        }
        onBattery = (type as String) == "Battery Power"
    }

    /// Battery charge in percent, if this Mac has a battery. For testing
    /// the low-battery warning, `WALLVUE_SIMULATE_BATTERY_LEVEL` in the
    /// launch environment overrides the reading.
    var batteryLevel: Int? {
        if let simulated = ProcessInfo.processInfo.environment["WALLVUE_SIMULATE_BATTERY_LEVEL"].flatMap(Int.init) {
            return simulated
        }
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  (info[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = info[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = info[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            return Int((Double(current) / Double(maximum) * 100).rounded())
        }
        return nil
    }

    /// macOS's estimate of the time left on battery, in seconds.
    var timeRemaining: Double? {
        let seconds = IOPSGetTimeRemainingEstimate()
        return seconds > 0 ? seconds : nil
    }

    /// The battery's full charge in watt-hours, read from the battery's
    /// own report. Nil on Macs without a battery.
    var batteryWattHours: Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        // macOS 26 lists the capacity at the top level; macOS 27 moved it
        // into the BatteryData dictionary.
        let details = property("BatteryData") as? [String: Any] ?? [:]
        func number(_ key: String) -> Double? {
            ((property(key) ?? details[key]) as? NSNumber)?.doubleValue
        }
        guard let milliampHours = number("AppleRawMaxCapacity") ?? number("NominalChargeCapacity") ?? number("DesignCapacity"),
              let millivolts = number("Voltage"), milliampHours > 0, millivolts > 0
        else { return nil }
        return milliampHours * millivolts / 1_000_000
    }
}
