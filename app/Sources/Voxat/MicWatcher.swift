import AppKit
import Combine
import CoreAudio

/// Who is recording right now, and from which microphone. Reads Core Audio's per-process objects
/// (macOS 14+) once a second on the main thread: a few property reads, no audio involved.
///
/// Drives the menu bar icon (live / warning), the "In use" list in the panel, and the status card.
final class MicWatcher: ObservableObject {
    static let shared = MicWatcher()

    enum Problem: Equatable {
        /// Voxat is on, but this app records from a different microphone.
        case bypassing(device: String)
        /// This app records from Voxat Mic, but Voxat is off, so it hears silence.
        case silent
    }

    /// One app (all its processes merged) that's recording right now.
    struct Client: Equatable, Identifiable {
        let id: String            // bundle ID, or the process name for command-line tools
        let name: String
        let appPath: String?      // for the icon
        let usesVoxat: Bool
        let device: String        // the microphone it records from
        let problem: Problem?     // nil when fine, ignored, or not a Dock app
        let isIgnored: Bool
    }

    /// Apps listening to Voxat Mic, plus Dock apps recording from another mic while Voxat is on.
    /// Problems first, then by name; stable so the UI doesn't reshuffle every second.
    @Published private(set) var clients: [Client] = []

    var warnings: [Client] { clients.filter { $0.problem != nil } }
    var voxatUsers: [Client] { clients.filter(\.usesVoxat) }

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

    func ignore(_ id: String) {
        ignored.insert(id)
        UserDefaults.standard.set(Array(ignored), forKey: Self.ignoredKey)
        refresh()
    }

    func resetIgnored() {
        ignored = []
        UserDefaults.standard.removeObject(forKey: Self.ignoredKey)
        refresh()
    }

    func refresh() {
        let found = scan()
        if found != clients { clients = found }
    }

    private func scan() -> [Client] {
        let model = MainActor.assumeIsolated { AppModel.shared }
        let voxatOn = MainActor.assumeIsolated { model.running || model.starting }
        guard let voxatMic = AudioDevices.device(uid: AudioDevices.virtualMicUID) else { return [] }

        struct Seen { var name: String; var appPath: String?; var isDockApp: Bool; var usesVoxat = false; var other: AudioObjectID? }
        var seen: [String: Seen] = [:]
        for process in Self.objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard Self.u32(process, kAudioProcessPropertyIsRunningInput) != 0 else { continue }
            let pid = Self.pid(process)
            guard pid != ownPID else { continue }
            let inputs = Self.objectList(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            guard !inputs.isEmpty else { continue }

            let key: String, entry: Seen
            if let app = Self.app(for: pid) {
                key = app.bundleID
                entry = seen[key] ?? Seen(name: app.name, appPath: app.path, isDockApp: app.isDockApp)
            } else if let path = Self.executablePath(pid) {
                key = (path as NSString).lastPathComponent
                entry = seen[key] ?? Seen(name: key, appPath: nil, isDockApp: false)
            } else { continue }
            var e = entry
            if inputs.contains(voxatMic) { e.usesVoxat = true } else { e.other = e.other ?? inputs.first }
            seen[key] = e
        }

        var result: [Client] = []
        for (id, e) in seen {
            let ignoredApp = ignored.contains(id)
            if e.usesVoxat {
                let problem: Problem? = !voxatOn && e.isDockApp && isEnabled && !ignoredApp ? .silent : nil
                result.append(Client(id: id, name: e.name, appPath: e.appPath, usesVoxat: true,
                                     device: "Voxat Mic", problem: problem, isIgnored: ignoredApp))
            } else if voxatOn, e.isDockApp, let other = e.other {
                // Recording from another mic only matters while Voxat is on; system daemons and
                // command-line tools never count (Siri, dictation, scripts).
                let device = AudioDevices.string(other, kAudioObjectPropertyName) ?? "another microphone"
                let problem: Problem? = isEnabled && !ignoredApp ? .bypassing(device: device) : nil
                result.append(Client(id: id, name: e.name, appPath: e.appPath, usesVoxat: false,
                                     device: device, problem: problem, isIgnored: ignoredApp))
            }
        }
        return result.sorted {
            ($0.problem != nil ? 0 : 1, $0.name.localizedLowercase) < ($1.problem != nil ? 0 : 1, $1.name.localizedLowercase)
        }
    }

    /// The app behind a process. Helpers (e.g. Dia's "Browser Helper (Aperitif)", which records for
    /// a Meet tab) resolve to the outermost .app they live in. They aren't registered with
    /// LaunchServices, so go by executable path. isDockApp excludes Siri, dictation, menu bar utilities.
    private static func app(for pid: pid_t) -> (bundleID: String, name: String, path: String, isDockApp: Bool)? {
        guard let path = executablePath(pid), let range = path.range(of: ".app/") else { return nil }
        let appPath = String(path[..<range.lowerBound]) + ".app"
        guard let bundle = Bundle(path: appPath), let id = bundle.bundleIdentifier else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        let isDockApp = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains { $0.activationPolicy == .regular }
        return (id, name, appPath, isDockApp)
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
