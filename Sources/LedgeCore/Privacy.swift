import AppKit
import CoreAudio
import CoreMediaIO

/// Which apps are using the microphone and whether any camera is on.
/// Push-driven: CoreAudio and CoreMediaIO "is running somewhere" listeners.
public final class PrivacyMonitor {
    public struct State: Equatable, Sendable {
        public var micApps: [String] = []
        public var micOn = false
        public var cameraOn = false
        public init() {}
    }

    public var onChange: ((State, State) -> Void)?
    public private(set) var state = State()
    /// Ledge's own camera use (the Mirror tab) is not reported.
    public var ignoreOwnCamera: () -> Bool = { false }

    private var inputDevice = AudioObjectID(kAudioObjectUnknown)
    private lazy var inputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
    private var cameras: [CMIOObjectID] = []
    private var pending: DispatchWorkItem?

    public init() {}

    public func start() {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [weak self] _, _ in
            self?.bindInput()
        }
        // Process list changes catch a second app starting to record on the same device.
        var p = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &p, .main) { [weak self] _, _ in
            self?.scheduleRefresh()
        }
        bindInput()
        bindCameras()
        refresh()
    }

    private func bindInput() {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        var r = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if inputDevice != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(inputDevice, &r, .main, inputListener)
        }
        inputDevice = id
        AudioObjectAddPropertyListenerBlock(id, &r, .main, inputListener)
        refresh()
    }

    private func bindCameras() {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                          mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                          mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, &size)
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, size, &size, &ids)
        cameras = ids
        for id in ids {
            var r = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                              mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
                                              mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
            CMIOObjectAddPropertyListenerBlock(id, &r, .main) { [weak self] _, _ in self?.scheduleRefresh() }
        }
    }

    private func scheduleRefresh() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    public func refresh() {
        var s = State()
        s.micOn = Self.isRunning(inputDevice)
        if s.micOn { s.micApps = Self.recordingApps() }
        s.cameraOn = cameras.contains { Self.cameraRunning($0) } && !ignoreOwnCamera()
        guard s != state else { return }
        let old = state
        state = s
        onChange?(old, s)
    }

    private static func isRunning(_ device: AudioObjectID) -> Bool {
        guard device != kAudioObjectUnknown else { return false }
        var running = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &a, 0, nil, &size, &running)
        return running != 0
    }

    private static func cameraRunning(_ id: CMIOObjectID) -> Bool {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                          mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
                                          mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
        var running = UInt32(0)
        var used: UInt32 = 0
        CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running)
        return running != 0
    }

    /// Apps with audio input running (macOS 14.2+ process objects).
    private static func recordingApps() -> [String] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
        var names: [String] = []
        for id in ids {
            var on = UInt32(0)
            var s = UInt32(MemoryLayout<UInt32>.size)
            var r = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &r, 0, nil, &s, &on) == noErr, on != 0 else { continue }
            var pid = pid_t(0)
            s = UInt32(MemoryLayout<pid_t>.size)
            var p = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(id, &p, 0, nil, &s, &pid)
            if let name = appName(pid), !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// Helper processes (e.g. "zoom.us Helper") report as their parent app where possible.
    private static func appName(_ pid: pid_t) -> String? {
        if let app = NSRunningApplication(processIdentifier: pid) {
            if app.activationPolicy == .regular, let n = app.localizedName { return n }
            if let url = app.bundleURL {
                // Walk up to an enclosing .app (helpers live inside their app's bundle).
                var u = url.deletingLastPathComponent()
                while u.path != "/" {
                    if u.pathExtension == "app", let b = Bundle(url: u) {
                        return (b.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? b.object(forInfoDictionaryKey: "CFBundleName")) as? String
                    }
                    u = u.deletingLastPathComponent()
                }
            }
            return app.localizedName
        }
        return nil
    }
}
