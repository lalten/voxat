import AppKit
import Combine
import CoreAudio

/// Notices apps that record from a microphone other than Voxat Mic (while Voxat is on), or from
/// Voxat Mic while Voxat is off (they'd hear silence). Uses Core Audio's per-process objects
/// (macOS 14+), polled once a second on the main thread: a few property reads, no audio involved.
final class MicWatcher: ObservableObject {
    static let shared = MicWatcher()

    enum Problem: Equatable {
        /// Voxat is on, but this app records from a different microphone.
        case bypassing(device: String)
        /// This app records from Voxat Mic, but Voxat is off, so it hears silence.
        case silent
    }

    struct Warning: Equatable, Identifiable {
        let bundleID: String
        let appName: String
        let problem: Problem
        var id: String { bundleID }
    }

    /// Current warnings, newest app first. Empty when everything routes through Voxat Mic.
    @Published private(set) var warnings: [Warning] = []

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey); refresh() }
    }
    @Published private(set) var ignored: Set<String>

    private static let enabledKey = "micWarningsEnabled"
    private static let ignoredKey = "micWarningsIgnored"
    private var timer: Timer?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private init() {
        let d = UserDefaults.standard
        isEnabled = d.object(forKey: Self.enabledKey) as? Bool ?? true
        ignored = Set(d.stringArray(forKey: Self.ignoredKey) ?? [])
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func ignore(_ bundleID: String) {
        ignored.insert(bundleID)
        UserDefaults.standard.set(Array(ignored), forKey: Self.ignoredKey)
        refresh()
    }

    func resetIgnored() {
        ignored = []
        UserDefaults.standard.removeObject(forKey: Self.ignoredKey)
        refresh()
    }

    func refresh() {
        let found = isEnabled ? scan() : []
        if found != warnings { warnings = found }
    }

    private func scan() -> [Warning] {
        let model = MainActor.assumeIsolated { AppModel.shared }
        let voxatOn = MainActor.assumeIsolated { model.running || model.starting }
        guard let voxatMic = AudioDevices.device(uid: AudioDevices.virtualMicUID) else { return [] }

        var result: [Warning] = []
        for process in Self.objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard Self.u32(process, kAudioProcessPropertyIsRunningInput) != 0 else { continue }
            let pid = Self.pid(process)
            guard pid != ownPID, let app = Self.userApp(for: pid), !ignored.contains(app.bundleID) else { continue }
            let inputs = Self.objectList(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            guard !inputs.isEmpty else { continue }

            let problem: Problem?
            if inputs.contains(voxatMic) {
                problem = voxatOn ? nil : .silent
            } else {
                problem = voxatOn ? .bypassing(device: AudioDevices.string(inputs[0], kAudioObjectPropertyName) ?? "another microphone") : nil
            }
            if let problem, !result.contains(where: { $0.bundleID == app.bundleID }) {
                result.append(Warning(bundleID: app.bundleID, appName: app.name, problem: problem))
            }
        }
        return result
    }

    /// The user-facing app behind a process. Helpers (e.g. Chrome's audio service, which does the
    /// recording for a Meet tab) resolve to the outermost .app they live in. Only apps with a Dock
    /// presence count, so Siri, dictation, menu bar utilities and command-line tools return nil.
    private static func userApp(for pid: pid_t) -> (bundleID: String, name: String)? {
        // Helpers aren't registered with LaunchServices (NSRunningApplication returns nil for, e.g.,
        // Dia's "Browser Helper (Aperitif)" that records for a Meet tab), so go by executable path.
        guard let path = executablePath(pid),
              let range = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app", options: .backwards) : nil)
        else { return nil }
        let appURL = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app")
        guard let bundle = Bundle(url: appURL), let id = bundle.bundleIdentifier,
              NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.activationPolicy == .regular })
        else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        return (id, name)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: Core Audio helpers

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func u32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func pid(_ object: AudioObjectID) -> pid_t {
        var addr = address(kAudioProcessPropertyPID)
        var value: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : -1
    }
}
