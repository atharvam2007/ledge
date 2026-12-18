import AppKit
import AudioToolbox
import CoreAudio

/// Volume and brightness, shown in the notch instead of the system pop-up.
///
/// - Volume changes are observed with CoreAudio property listeners (any source:
///   keys, Control Center, AirPods), so they show even without Accessibility.
/// - With Accessibility, a session event tap takes over the volume, mute and
///   brightness keys, applies the change itself and swallows the key, so macOS
///   does not show its own pop-up. Without it the keys pass through untouched.
public final class LevelMonitor {
    public enum Level: Equatable, Sendable {
        case volume(Float, muted: Bool)
        case brightness(Float)
    }

    public var onChange: ((Level) -> Void)?
    /// Take over the media keys (needs Accessibility). Off = observe only.
    public var interceptKeys = true {
        didSet { interceptKeys ? startTap() : stopTap() }
    }
    public private(set) var isIntercepting = false

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var quietUntil = Date.distantPast
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private let listenerQueue = DispatchQueue.main

    public init() {}

    public func start() {
        listenDefaultDevice()
        bindDevice()
        if interceptKeys { startTap() }
    }

    /// Call after Accessibility is granted.
    public func retryTap() {
        if interceptKeys && tap == nil { startTap() }
    }

    // MARK: Volume (CoreAudio)

    private func address(_ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func listenDefaultDevice() {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, listenerQueue) { [weak self] _, _ in
            self?.bindDevice()
        }
    }

    private var boundDevice = AudioObjectID(kAudioObjectUnknown)
    private lazy var volumeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.volumeChanged() }

    private func bindDevice() {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        guard id != boundDevice else { return }
        if boundDevice != kAudioObjectUnknown {
            for sel in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
                var b = address(sel, kAudioDevicePropertyScopeOutput)
                AudioObjectRemovePropertyListenerBlock(boundDevice, &b, listenerQueue, volumeListener)
            }
        }
        boundDevice = id
        device = id
        // Switching outputs (AirPods connecting) changes the volume; don't flash for that.
        quietUntil = Date().addingTimeInterval(1.5)
        for sel in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
            var b = address(sel, kAudioDevicePropertyScopeOutput)
            AudioObjectAddPropertyListenerBlock(id, &b, listenerQueue, volumeListener)
        }
    }

    private var lastVolume: (Float, Bool)?

    private func volumeChanged() {
        guard let v = volume else { return }
        let m = muted
        if let last = lastVolume, abs(last.0 - v) < 0.001, last.1 == m { return }
        lastVolume = (v, m)
        guard Date() > quietUntil else { return }
        onChange?(.volume(v, muted: m))
    }

    private var volume: Float? {
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectGetPropertyData(device, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    private var muted: Bool {
        var m = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var a = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &a) else { return false }
        AudioObjectGetPropertyData(device, &a, 0, nil, &size, &m)
        return m != 0
    }

    private var volumeSettable: Bool {
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(device, &a) && AudioObjectIsPropertySettable(device, &a, &settable) == noErr && settable.boolValue
    }

    private func setVolume(_ v: Float) {
        var value = Float32(min(max(v, 0), 1))
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        if value > 0 && muted { setMuted(false) }
    }

    private func setMuted(_ on: Bool) {
        var m = UInt32(on ? 1 : 0)
        var a = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &a) else { return }
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
    }

    // MARK: Brightness (DisplayServices, private but stable since 10.12)

    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getBrightness: GetBrightness? = displayServices.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetBrightness.self) }
    private static let setBrightness: SetBrightness? = displayServices.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetBrightness.self) }

    private var builtInDisplay: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(8, &ids, &count)
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    private var brightness: Float? {
        guard let d = builtInDisplay, let get = Self.getBrightness else { return nil }
        var b: Float = 0
        return get(d, &b) == 0 ? b : nil
    }

    // MARK: Key tap

    private static let keySoundUp = 0, keySoundDown = 1, keyBrightUp = 2, keyBrightDown = 3, keyMute = 7

    private func startTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << 14) // NX_SYSDEFINED
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, event, ctx in
            guard let ctx else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<LevelMonitor>.fromOpaque(ctx).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }, userInfo: ctx) else { return }
        tap = t
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        isIntercepting = true
    }

    private func stopTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        tap = nil
        tapSource = nil
        isIntercepting = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard let ns = NSEvent(cgEvent: event), ns.type == .systemDefined, ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let key = (ns.data1 & 0xFFFF0000) >> 16
        let down = ((ns.data1 & 0xFF00) >> 8) == 0xA
        // Option+Shift: quarter steps, like macOS.
        let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
        let step: Float = fine ? 1 / 64 : 1 / 16

        switch key {
        case Self.keySoundUp, Self.keySoundDown, Self.keyMute:
            guard volumeSettable, let v = volume else { return Unmanaged.passUnretained(event) }
            if down {
                if key == Self.keyMute {
                    setMuted(!muted)
                } else {
                    let target = ((v / step).rounded() + (key == Self.keySoundUp ? 1 : -1)) * step
                    setVolume(target)
                    if target <= 0 { setMuted(true) }
                }
                // Repeated presses at the limits don't change anything; still show the bar.
                lastVolume = nil
                quietUntil = .distantPast
                volumeChanged()
            }
            return nil
        case Self.keyBrightUp, Self.keyBrightDown:
            guard let d = builtInDisplay, let set = Self.setBrightness, let b = brightness else {
                return Unmanaged.passUnretained(event)
            }
            if down {
                let target = min(max(((b / step).rounded() + (key == Self.keyBrightUp ? 1 : -1)) * step, 0), 1)
                _ = set(d, target)
                onChange?(.brightness(target))
            }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
}
