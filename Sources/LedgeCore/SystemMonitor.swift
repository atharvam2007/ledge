import Foundation
import IOBluetooth
import IOKit
import IOKit.ps

// MARK: - Models

public struct PowerState: Equatable, Sendable {
    public var percent: Int
    public var onAC: Bool
    public var isCharging: Bool
    /// Minutes, when macOS has an estimate.
    public var minutesToEmpty: Int?
    public var minutesToFull: Int?
    public var lowPowerMode: Bool
}

public struct ConnectedDevice: Equatable, Sendable {
    public enum Kind: Sendable { case airpods, headphones, speaker, keyboard, mouse, trackpad, controller, other }
    public var id: String          // Bluetooth address
    public var name: String
    public var kind: Kind
    /// Single battery level (keyboards, mice, most headphones).
    public var battery: Int?
    /// AirPods-style levels.
    public var left: Int?
    public var right: Int?
    public var caseLevel: Int?

    public init(id: String, name: String, kind: Kind, battery: Int?, left: Int?, right: Int?, caseLevel: Int?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.battery = battery
        self.left = left
        self.right = right
        self.caseLevel = caseLevel
    }

    /// "82%", "L 82% R 80%", or nil.
    public var batteryText: String? {
        if let l = left, let r = right {
            return abs(l - r) <= 5 ? "\(min(l, r))%" : "L \(l)% R \(r)%"
        }
        if let b = battery ?? left ?? right { return "\(b)%" }
        return nil
    }

    public var lowestLevel: Int? { [battery, left, right].compactMap { $0 }.min() }
}

public enum SystemEvent: Equatable, Sendable {
    case pluggedIn(PowerState)
    case unplugged(PowerState)
    case lowBattery(Int)
    case fullyCharged
    case lowPowerMode(Bool)
    case deviceConnected(ConnectedDevice)
    case deviceDisconnected(ConnectedDevice)
    case downloadFinished(String)   // file name
}

// MARK: - Monitor

/// Battery, Bluetooth devices and Downloads, all push-driven:
/// - power: IOPSNotificationCreateRunLoopSource (fires on changes only)
/// - Bluetooth: IOBluetooth connect/disconnect notifications
/// - Downloads (opt-in): a DispatchSource on the folder's vnode
/// No polling and no timers.
public final class SystemMonitor: NSObject {
    public var onEvent: ((SystemEvent) -> Void)?
    public var onPowerChange: ((PowerState) -> Void)?
    public var onDevicesChange: (([ConnectedDevice]) -> Void)?

    public private(set) var power: PowerState?
    public private(set) var devices: [ConnectedDevice] = []

    /// Warn at these levels once per discharge.
    public var lowBatteryLevels = [20, 10, 5]
    private var warned = Set<Int>()
    private var announcedFull = false

    private var powerSource: CFRunLoopSource?
    private var connectNote: IOBluetoothUserNotification?
    private var disconnectNotes: [String: IOBluetoothUserNotification] = [:]
    private var lowPowerObserver: NSObjectProtocol?
    private var downloadsWatcher: DispatchSourceFileSystemObject?
    private var downloadsFD: Int32 = -1
    private var knownDownloads = Set<String>()
    private var downloadsScan: DispatchWorkItem?
    private var started = false

    public override init() { super.init() }

    public func start() {
        guard !started else { return }
        started = true
        startPower()
        startBluetooth()
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.readPower(announce: false)
            self?.onEvent?(.lowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled))
        }
    }

    public func stop() {
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .defaultMode) }
        powerSource = nil
        connectNote?.unregister()
        disconnectNotes.values.forEach { $0.unregister() }
        disconnectNotes.removeAll()
        if let lowPowerObserver { NotificationCenter.default.removeObserver(lowPowerObserver) }
        setWatchDownloads(false)
        started = false
    }

    // MARK: Power

    private func startPower() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<SystemMonitor>.fromOpaque(ctx).takeUnretainedValue()
            me.readPower(announce: true)
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            powerSource = src
        }
        readPower(announce: false)
    }

    private func readPower(announce: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for src in list {
            guard let d = IOPSGetPowerSourceDescription(info, src)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            let state = PowerState(
                percent: d[kIOPSCurrentCapacityKey] as? Int ?? 0,
                onAC: (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue,
                isCharging: d[kIOPSIsChargingKey] as? Bool ?? false,
                minutesToEmpty: (d[kIOPSTimeToEmptyKey] as? Int).flatMap { $0 > 0 ? $0 : nil },
                minutesToFull: (d[kIOPSTimeToFullChargeKey] as? Int).flatMap { $0 > 0 ? $0 : nil },
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
            let old = power
            guard state != old else { return }
            power = state
            onPowerChange?(state)
            guard announce, let old else { return }
            if state.onAC && !old.onAC {
                warned.removeAll()
                onEvent?(.pluggedIn(state))
            } else if !state.onAC && old.onAC {
                announcedFull = false
                onEvent?(.unplugged(state))
            }
            if !state.onAC, let level = lowBatteryLevels.sorted().first(where: { state.percent <= $0 && !warned.contains($0) }) {
                lowBatteryLevels.filter { $0 >= level }.forEach { warned.insert($0) }
                onEvent?(.lowBattery(state.percent))
            }
            if state.onAC && state.percent >= 100 && old.percent < 100 && !announcedFull {
                announcedFull = true
                onEvent?(.fullyCharged)
            }
            return
        }
    }

    // MARK: Bluetooth

    private func startBluetooth() {
        connectNote = IOBluetoothDevice.register(forConnectNotifications: self,
                                                 selector: #selector(deviceConnected(_:device:)))
        // Devices already connected at launch: track quietly.
        for dev in (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] where dev.isConnected() {
            track(dev, announce: false)
        }
        publishDevices()
    }

    @objc private func deviceConnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { self.track(device, announce: true) }
    }

    @objc private func deviceDisconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async {
            let id = device.addressString ?? ""
            self.disconnectNotes[id]?.unregister()
            self.disconnectNotes[id] = nil
            if let gone = self.devices.first(where: { $0.id == id }) {
                self.devices.removeAll { $0.id == id }
                self.publishDevices()
                self.onEvent?(.deviceDisconnected(gone))
            }
        }
    }

    private func track(_ dev: IOBluetoothDevice, announce: Bool) {
        let kind = Self.kind(of: dev)
        // Phones, watches and computers connect constantly in the background; skip them.
        guard kind != nil, let id = dev.addressString else { return }
        if disconnectNotes[id] == nil {
            disconnectNotes[id] = dev.register(forDisconnectNotification: self,
                                               selector: #selector(deviceDisconnected(_:device:)))
        }
        var device = Self.describe(dev, kind: kind!)
        devices.removeAll { $0.id == id }
        devices.append(device)
        publishDevices()
        guard announce else { return }
        if device.batteryText != nil {
            onEvent?(.deviceConnected(device))
        } else {
            // AirPods report their levels a moment after connecting.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, dev.isConnected() else { return }
                device = Self.describe(dev, kind: kind!)
                if let i = self.devices.firstIndex(where: { $0.id == id }) { self.devices[i] = device }
                self.publishDevices()
                self.onEvent?(.deviceConnected(device))
            }
        }
    }

    /// Re-reads battery levels of connected devices (cheap; called when the panel opens).
    public func refreshDevices() {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        var updated: [ConnectedDevice] = []
        for d in devices {
            if let dev = paired.first(where: { $0.addressString == d.id }), dev.isConnected() {
                updated.append(Self.describe(dev, kind: d.kind))
            }
        }
        if updated != devices {
            devices = updated
            publishDevices()
        }
    }

    private func publishDevices() {
        devices.sort { $0.name < $1.name }
        onDevicesChange?(devices)
    }

    private static func describe(_ dev: IOBluetoothDevice, kind: ConnectedDevice.Kind) -> ConnectedDevice {
        func level(_ key: String) -> Int? {
            guard dev.responds(to: NSSelectorFromString(key)), let v = dev.value(forKey: key) as? Int, v > 0 else { return nil }
            return v
        }
        let name = dev.name ?? "Bluetooth device"
        var single = level("batteryPercentSingle") ?? level("batteryPercentCombined")
        if single == nil, let hid = hidBattery(named: name) { single = hid }
        return ConnectedDevice(id: dev.addressString ?? name, name: name, kind: kind,
                               battery: single, left: level("batteryPercentLeft"),
                               right: level("batteryPercentRight"), caseLevel: level("batteryPercentCase"))
    }

    /// Apple keyboards, mice and trackpads publish BatteryPercent in the IORegistry.
    private static func hidBattery(named name: String) -> Int? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleDeviceManagementHIDEventService"), &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        var service = IOIteratorNext(iter)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
            let product = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            if product == name,
               let pct = IORegistryEntryCreateCFProperty(service, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int {
                return pct
            }
        }
        return nil
    }

    private static func kind(of dev: IOBluetoothDevice) -> ConnectedDevice.Kind? {
        let name = (dev.name ?? "").lowercased()
        if name.contains("airpods") { return .airpods }
        switch dev.deviceClassMajor {
        case UInt32(kBluetoothDeviceClassMajorAudio):
            // Minor 0x06 headphones, 0x01 headset, 0x05 loudspeaker.
            return dev.deviceClassMinor == 0x05 ? .speaker : .headphones
        case UInt32(kBluetoothDeviceClassMajorPeripheral):
            if name.contains("trackpad") { return .trackpad }
            if name.contains("mouse") { return .mouse }
            if name.contains("keyboard") { return .keyboard }
            if name.contains("controller") || name.contains("dualsense") || name.contains("xbox") { return .controller }
            return .other
        default:
            return nil
        }
    }

    // MARK: Downloads (opt-in: reading ~/Downloads asks for permission once)

    public func setWatchDownloads(_ on: Bool) {
        if !on {
            downloadsWatcher?.cancel()
            downloadsWatcher = nil
            return
        }
        guard downloadsWatcher == nil,
              let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        downloadsFD = open(dir.path, O_EVTONLY)
        guard downloadsFD >= 0 else { return }
        knownDownloads = Set(currentDownloads(in: dir))
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: downloadsFD, eventMask: [.write, .rename], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleDownloadsScan(dir) }
        let fd = downloadsFD
        src.setCancelHandler { close(fd) }
        src.resume()
        downloadsWatcher = src
    }

    private func scheduleDownloadsScan(_ dir: URL) {
        // Browsers rename temp files several times; wait for things to settle.
        downloadsScan?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Set(self.currentDownloads(in: dir))
            let added = now.subtracting(self.knownDownloads)
            self.knownDownloads = now
            if let name = added.sorted().last { self.onEvent?(.downloadFinished(name)) }
        }
        downloadsScan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func currentDownloads(in dir: URL) -> [String] {
        let partial = ["crdownload", "download", "part", "partial", "tmp"]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && !partial.contains(($0 as NSString).pathExtension.lowercased()) }
    }
}
