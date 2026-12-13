import AVFoundation
import AppKit
import CoreAudio
import CoreAudioKit
import ServiceManagement

struct EffectInfo: Identifiable, Hashable {
    let component: AVAudioUnitComponent
    var id: String { "\(component.manufacturerName)/\(component.name)/\(component.audioComponentDescription.componentSubType)" }
    var name: String { component.name }
    var manufacturer: String { component.manufacturerName }
}

/// A loaded plugin instance in the active profile's chain. `id` matches its EffectConfig.
final class EffectSlot: Identifiable, ObservableObject {
    let id: UUID
    let unit: AVAudioUnit
    let name: String
    let manufacturer: String

    @Published var bypassed: Bool {
        didSet { unit.auAudioUnit.shouldBypassEffect = bypassed }
    }

    init(id: UUID, unit: AVAudioUnit, name: String, manufacturer: String, bypassed: Bool = false) {
        self.id = id
        self.unit = unit
        self.name = name
        self.manufacturer = manufacturer
        self.bypassed = bypassed
        unit.auAudioUnit.shouldBypassEffect = bypassed
    }

    var latencyMs: Double { unit.auAudioUnit.latency * 1000 }
    var componentKey: String { ComponentKey.make(unit.audioComponentDescription) }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    /// The user's switch: Voxat Mic is available. Persisted.
    @Published private(set) var enabled = UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true
    /// The real mic is open and the chain is processing. Only while enabled *and* something needs it
    /// (see `demand`), so macOS doesn't show Voxat as recording all day.
    @Published private(set) var running = false
    @Published private(set) var starting = true
    @Published private(set) var statusMessage: String?
    @Published private(set) var inputDevices: [AudioDevice] = []
    @Published private(set) var activeMicName = ""
    @Published private(set) var effects: [EffectSlot] = []
    @Published private(set) var availableEffects: [EffectInfo] = []
    @Published private(set) var latencyMs = 0.0
    @Published private(set) var driverState = DriverInstaller.state
    @Published private(set) var driverBusy = false
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfileID = UUID()
    @Published private(set) var switchingTo: UUID?
    /// The active chain's plugins are loading at launch.
    @Published private(set) var chainLoading = false
    /// Plugins that crashed Voxat while loading. Not loaded again until the user asks (Try Again).
    @Published private(set) var crashedPlugins: Set<String> = PluginLoadGuard.crashedAtLastRun()

    /// Loaded plugin instances not used by the active chain, kept warm for instant profile switches.
    private var unitPool: [String: [PooledUnit]] = [:]
    private struct PooledUnit { let unit: AVAudioUnit; let since: Date }
    /// Spare instances idle longer than this are released to free memory.
    private static let poolIdleLimit: TimeInterval = 10 * 60
    private var poolTimer: Timer?
    /// Each plugin's settings right after loading, used to reset a reused instance to defaults.
    private var factoryStates: [String: Data] = [:]
    /// Last known latency per plugin type, so inactive profiles can show it too.
    private(set) var latencyCache: [String: Double] = [:]

    enum TestState: Equatable { case idle, recording, ready, playing }
    @Published private(set) var testState = TestState.idle { didSet { if testState != oldValue { reconcile() } } }
    @Published private(set) var testProgress = 0.0
    /// Which take you hear. Both play in sync, so switching mid-sentence is an instant A/B.
    @Published var testListenProcessed = true { didSet { applyListenVolumes() } }
    /// Playback position, 0...1.
    @Published private(set) var testPlayhead = 0.0
    @Published private(set) var testAnalysis: TestAnalysis?
    /// Recent takes (newest first), so different chains can be compared. Kept in memory only.
    @Published private(set) var testTakes: [TestTake] = []
    @Published private(set) var selectedTakeID: UUID?
    static let maxTakes = 5
    static let testSeconds = 10.0
    private var testBuffers: (raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer)?
    private var playerEngine: AVAudioEngine?
    private var rawPlayer: AVAudioPlayerNode?
    private var processedPlayer: AVAudioPlayerNode?
    private var playStartFrame: AVAudioFramePosition = 0
    private var playheadTimer: Timer?
    private var playToken = 0
    private var testTimer: Timer?
    @Published var micUID: String {
        didSet {
            UserDefaults.standard.set(micUID, forKey: "micUID")
            if running { restart() }
        }
    }
    @Published var bypassAll = false {
        didSet {
            pipeline.bypassAll.store(bypassAll, ordering: .relaxed)
            updateLatency()
        }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                statusMessage = "Launch at login: \(error.localizedDescription)"
            }
        }
    }

    let pipeline = Pipeline()
    private var listeners: [() -> Void] = []
    private var micListeners: [() -> Void] = []
    private var restartWork: DispatchWorkItem?
    private var saveTimer: Timer?
    private var pluginWindows: [UUID: NSWindow] = [:] { didSet { reconcile() } }

    // MARK: - On-demand mic

    /// Some app is reading Voxat Mic (reported by the driver, no polling).
    private var voxatMicInUse = false
    private var voxatMicID: AudioObjectID?
    private var voxatMicListener: (() -> Void)?
    /// Visible UI that shows live audio: the main window, the menu bar panel.
    private var previewSources: Set<String> = []
    private var idleStopWork: DispatchWorkItem?
    private var profilesLoaded = false
    /// How long the mic stays open after the last listener leaves (quick rejoins don't restart).
    private static let idleGrace: TimeInterval = 3

    private var demand: Bool {
        voxatMicInUse || !previewSources.isEmpty || !pluginWindows.isEmpty || testState == .recording
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: "enabled")
        if on { reclaimDefaultInput() } else { handBackDefaultInput() }
        reconcile()
    }

    // MARK: - Default input hand-off
    //
    // If "Voxat Mic" is the Mac's default input, apps that follow the default would hear silence
    // while Voxat is off or quit. So turning Voxat off (or quitting) switches the default back to
    // the real mic, and turning it on again switches it back to Voxat Mic, unless the user picked
    // a different default in the meantime.

    private static let handedBackKey = "defaultInputHandedBackTo"

    /// Voxat is going off: if Voxat Mic is the default, make the real mic the default again.
    func handBackDefaultInput() {
        guard voxatMicIsDefault, let real = resolveMic(),
              let uid = inputDevices.first(where: { $0.id == real })?.uid else { return }
        if AudioDevices.setDefaultInputDevice(real) {
            UserDefaults.standard.set(uid, forKey: Self.handedBackKey)
        }
    }

    /// Voxat is on again: take the default back, if it's still the mic we handed it to.
    func reclaimDefaultInput() {
        guard let uid = UserDefaults.standard.string(forKey: Self.handedBackKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.handedBackKey)
        guard let current = AudioDevices.defaultInputDevice(),
              inputDevices.first(where: { $0.id == current })?.uid == uid,
              let voxat = AudioDevices.device(uid: AudioDevices.virtualMicUID) else { return }
        AudioDevices.setDefaultInputDevice(voxat)
    }

    /// The window or panel became visible (open the mic for the live waveform) or hidden.
    func setPreview(_ source: String, visible: Bool) {
        if visible { previewSources.insert(source) } else { previewSources.remove(source) }
        reconcile()
    }

    /// Opens the mic when enabled and needed; closes it (after a grace period) when not.
    private func reconcile() {
        guard profilesLoaded, !driverBusy else { return }
        idleStopWork?.cancel(); idleStopWork = nil
        if enabled && demand {
            if !running { start() }
        } else if running {
            if !enabled { stop(); return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.running, !self.demand else { return }
                self.stop()
            }
            idleStopWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleGrace, execute: work)
        }
    }

    /// Follows the driver's "Voxat Mic is running somewhere" flag (re-attached if the device changes).
    private func watchVoxatMic() {
        let id = AudioDevices.device(uid: AudioDevices.virtualMicUID)
        guard id != voxatMicID else { return }
        voxatMicListener?(); voxatMicListener = nil
        voxatMicID = id
        guard let id else { voxatMicInUse = false; return }
        let update = { [weak self] in
            guard let self else { return }
            let inUse = AudioDevices.isRunningSomewhere(id)
            if inUse != self.voxatMicInUse { self.voxatMicInUse = inUse; self.reconcile() }
        }
        voxatMicListener = AudioDevices.listen(id, kAudioDevicePropertyDeviceIsRunningSomewhere) { update() }
        update()
    }

    static let systemDefaultUID = ""

    private init() {
        micUID = UserDefaults.standard.string(forKey: "micUID") ?? Self.systemDefaultUID
        refreshDevices()
        BuiltIn.register()
        loadTakes()
        availableEffects = Self.scanEffects()

        let sys = AudioObjectID(kAudioObjectSystemObject)
        listeners.append(AudioDevices.listen(sys, kAudioHardwarePropertyDevices) { [weak self] in
            self?.devicesChanged()
        })
        listeners.append(AudioDevices.listen(sys, kAudioHardwarePropertyDefaultInputDevice) { [weak self] in
            guard let self, self.micUID == Self.systemDefaultUID, self.running else { return }
            self.scheduleRestart()
        })

        saveTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.saveChain() }
        }

        Task {
            await restoreProfiles()
            // New users get the question from the setup window, with an explanation first.
            if Onboarding.isDone, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            profilesLoaded = true
            if enabled { reclaimDefaultInput() }   // after a quit that handed it back
            if case .profile(let id)? = UIState.shared.selection, id != activeProfileID {
                UIState.shared.selection = .profile(activeProfileID)
            }
            starting = false
            watchVoxatMic()
            reconcile()
        }
    }

    // MARK: - Devices

    private func refreshDevices() {
        inputDevices = AudioDevices.inputDevices()
    }

    private func devicesChanged() {
        refreshDevices()
        watchVoxatMic()
        if running, resolveMic() != pipelineMicID { scheduleRestart() }
        if !running, statusMessage != nil { scheduleRestart() }   // e.g. driver just appeared
    }

    private var pipelineMicID: AudioObjectID?

    /// The selected mic, falling back to the system default (never our own virtual mic).
    private func resolveMic() -> AudioObjectID? {
        if micUID != Self.systemDefaultUID, let dev = inputDevices.first(where: { $0.uid == micUID }) {
            return dev.id
        }
        if let def = AudioDevices.defaultInputDevice(), inputDevices.contains(where: { $0.id == def }) {
            return def
        }
        return inputDevices.first(where: { $0.name.localizedCaseInsensitiveContains("macbook") })?.id ?? inputDevices.first?.id
    }

    // MARK: - Running

    func start() {
        defer { starting = false }
        guard let mic = resolveMic() else {
            statusMessage = "No input device found."
            running = false
            return
        }
        do {
            try pipeline.start(micID: mic, effects: effects.map(\.unit))
            pipelineMicID = mic
            activeMicName = inputDevices.first(where: { $0.id == mic })?.name ?? "Unknown"
            running = true
            statusMessage = nil
            watchMic(mic)
        } catch PipelineError.driverMissing {
            running = false
            driverState = DriverInstaller.state
            statusMessage = nil
        } catch {
            running = false
            statusMessage = error.localizedDescription
        }
        updateLatency()
    }

    // MARK: - Test recording

    func startTest() {
        guard enabled else { return }
        if !running { start() }   // a recording is demand of its own (testState == .recording keeps it open)
        guard running else { return }
        stopPlayback()
        pipeline.startTestRecording(seconds: Self.testSeconds)
        testState = .recording
        testProgress = 0
        testTimer?.invalidate()
        testTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.pollTest() }
        }
    }

    private func pollTest() {
        testProgress = pipeline.testProgress
        guard !pipeline.isTestRecording else { return }
        testTimer?.invalidate()
        testTimer = nil
        finishTest()
        if testBuffers != nil { playTest(from: 0) }
    }

    func cancelTest() {
        pipeline.cancelTestRecording()
        testTimer?.invalidate()
        testTimer = nil
        finishTest()
    }

    /// Aligns the takes and builds the diff.
    private func finishTest() {
        if let bufs = pipeline.takeTestRecording() {
            let aligned = TestAnalysis.align(raw: bufs.raw, processed: bufs.processed)
            let p = activeProfile
            let take = TestTake(profileName: p?.name ?? "Profile", icon: p?.icon ?? "slider.horizontal.3",
                                color: p?.color ?? .teal,
                                chain: bypassAll ? "Bypassed" : effects.filter { !$0.bypassed }.map(\.name).joined(separator: " → "),
                                date: Date(), buffers: aligned,
                                analysis: TestAnalysis.analyze(raw: aligned.raw, processed: aligned.processed))
            testTakes.insert(take, at: 0)
            let dropped = testTakes.dropFirst(Self.maxTakes).map(\.id)
            if !dropped.isEmpty { testTakes.removeLast(dropped.count) }
            let root = Self.takesDir
            Task.detached(priority: .utility) {
                TakeStore.save(take, in: root)
                for id in dropped { TakeStore.delete(id, in: root) }
            }
            show(take)
            testListenProcessed = true
        }
        testState = testBuffers == nil ? .idle : .ready
    }

    var hasTestRecording: Bool { testBuffers != nil }

    static var takesDir: URL { supportDir.appendingPathComponent("Takes") }

    /// Restores saved takes (at launch), without replacing any recorded meanwhile.
    func loadTakes() {
        let root = Self.takesDir, limit = Self.maxTakes
        Task.detached(priority: .utility) {
            let saved = TakeStore.load(from: root, limit: limit)
            await MainActor.run {
                let model = AppModel.shared
                let known = Set(model.testTakes.map(\.id))
                model.testTakes = Array((model.testTakes + saved.filter { !known.contains($0.id) })
                    .sorted { $0.date > $1.date }.prefix(limit))
                if model.selectedTakeID == nil, let first = model.testTakes.first, model.testState == .idle {
                    model.show(first)
                    model.testState = .ready
                }
            }
        }
    }

    func revealTake(_ id: UUID) {
        NSWorkspace.shared.activateFileViewerSelecting([Self.takesDir.appendingPathComponent(id.uuidString)])
    }

    func deleteTake(_ id: UUID) {
        guard let i = testTakes.firstIndex(where: { $0.id == id }) else { return }
        if selectedTakeID == id { stopPlayback() }
        testTakes.remove(at: i)
        let root = Self.takesDir
        Task.detached(priority: .utility) { TakeStore.delete(id, in: root) }
        if selectedTakeID == id {
            if let next = testTakes.first { show(next); testState = .ready } else {
                selectedTakeID = nil; testBuffers = nil; testAnalysis = nil; testState = .idle
            }
        }
    }

    func selectTake(_ id: UUID) {
        guard let take = testTakes.first(where: { $0.id == id }), id != selectedTakeID else { return }
        let wasPlaying = testState == .playing
        stopPlayback()
        show(take)
        testState = .ready
        if wasPlaying { playTest(from: 0) }
    }

    private func show(_ take: TestTake) {
        selectedTakeID = take.id
        testBuffers = take.buffers
        testAnalysis = take.analysis
        testPlayhead = 0
    }

    /// Plays both takes in sync from `fraction` (or the current playhead); you hear one of them.
    func playTest(from fraction: Double? = nil) {
        guard let bufs = testBuffers, bufs.raw.frameLength > 0 else { return }
        stopPlayback()
        let total = AVAudioFramePosition(bufs.raw.frameLength)
        var startFraction = fraction ?? testPlayhead
        if startFraction >= 0.995 { startFraction = 0 }
        let start = AVAudioFramePosition(startFraction * Double(total))

        let engine = AVAudioEngine()
        let rawNode = AVAudioPlayerNode(), procNode = AVAudioPlayerNode()
        for node in [rawNode, procNode] {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: bufs.raw.format)
        }
        do {
            try engine.start()
        } catch {
            statusMessage = "Playback failed: \(error.localizedDescription)"
            return
        }
        playToken += 1
        let token = playToken
        rawNode.scheduleBuffer(Self.slice(bufs.raw, from: start), at: nil)
        procNode.scheduleBuffer(Self.slice(bufs.processed, from: start), at: nil, options: [],
                                completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in
                let model = AppModel.shared
                guard model.playToken == token else { return }
                model.stopPlayback()
                model.testPlayhead = 0
            }
        }
        // Same start time for both, so they stay sample-aligned.
        let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.05))
        rawNode.play(at: when)
        procNode.play(at: when)

        playerEngine = engine
        rawPlayer = rawNode
        processedPlayer = procNode
        playStartFrame = start
        applyListenVolumes()
        testState = .playing
        playheadTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.updatePlayhead() }
        }
    }

    func toggleTestPlayback() {
        testState == .playing ? stopPlayback() : playTest()
    }

    /// Click on the diff: jump there (keeps playing if it was).
    func seekTest(to fraction: Double) {
        let f = max(0, min(1, fraction))
        if testState == .playing { playTest(from: f) } else { testPlayhead = f }
    }

    private func updatePlayhead() {
        guard let node = processedPlayer, let bufs = testBuffers,
              let nodeTime = node.lastRenderTime, let t = node.playerTime(forNodeTime: nodeTime) else { return }
        let total = Double(bufs.raw.frameLength)
        testPlayhead = max(0, min(1, Double(playStartFrame + t.sampleTime) / total))
    }

    private func applyListenVolumes() {
        rawPlayer?.volume = testListenProcessed ? 0 : 1
        processedPlayer?.volume = testListenProcessed ? 1 : 0
    }

    private static func slice(_ buffer: AVAudioPCMBuffer, from start: AVAudioFramePosition) -> AVAudioPCMBuffer {
        let count = max(0, Int(buffer.frameLength) - Int(start))
        let out = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(max(count, 1)))!
        out.frameLength = AVAudioFrameCount(count)
        if count > 0 { out.floatChannelData![0].update(from: buffer.floatChannelData![0] + Int(start), count: count) }
        return out
    }

    /// Stops playback, keeping the playhead where it was.
    func stopPlayback() {
        playToken += 1
        playheadTimer?.invalidate(); playheadTimer = nil
        rawPlayer?.stop(); processedPlayer?.stop()
        playerEngine?.stop()
        rawPlayer = nil; processedPlayer = nil; playerEngine = nil
        if testState == .playing { testState = .ready }
    }

    // MARK: - Driver

    func installDriver() { runDriverTask(DriverInstaller.install, expectDevice: true) }
    func uninstallDriver() { runDriverTask(DriverInstaller.uninstall, expectDevice: false) }

    private func runDriverTask(_ task: @escaping () async throws -> Void, expectDevice: Bool) {
        guard !driverBusy else { return }
        driverBusy = true
        statusMessage = nil
        stop()
        Task {
            defer { driverBusy = false }
            do {
                try await task()
                // CoreAudio restarts after install; wait for the device to (dis)appear.
                for _ in 0..<50 {
                    if (AudioDevices.device(uid: AudioDevices.feedUID) != nil) == expectDevice { break }
                    try? await Task.sleep(for: .milliseconds(200))
                }
                try? await Task.sleep(for: .milliseconds(500))
            } catch {
                statusMessage = error.localizedDescription
            }
            driverState = DriverInstaller.state
            refreshDevices()
            driverBusy = false
            watchVoxatMic()
            reconcile()
        }
    }

    func stop() {
        if testState == .recording { cancelTest() }
        pipeline.stop()
        micListeners.forEach { $0() }
        micListeners = []
        pipelineMicID = nil
        running = false
    }

    func toggle() { setEnabled(!enabled) }

    /// Makes "Voxat Mic" the Mac's default input, so apps that follow the default use it.
    /// Pins the current real mic first: "System Default" would otherwise stop meaning that mic.
    func makeVoxatMicDefault() {
        guard let voxat = AudioDevices.device(uid: AudioDevices.virtualMicUID) else { return }
        if micUID == Self.systemDefaultUID, let def = AudioDevices.defaultInputDevice(),
           let real = inputDevices.first(where: { $0.id == def }) {
            micUID = real.uid
        }
        AudioDevices.setDefaultInputDevice(voxat)
        UserDefaults.standard.removeObject(forKey: Self.handedBackKey)
    }

    var voxatMicIsDefault: Bool {
        guard let voxat = AudioDevices.device(uid: AudioDevices.virtualMicUID) else { return false }
        return AudioDevices.defaultInputDevice() == voxat
    }

    func restart() {
        let wasRunning = running
        stop()
        if wasRunning { start() } else { reconcile() }   // e.g. the driver just appeared
    }

    private func scheduleRestart() {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Restart if the mic changes sample rate (e.g. AirPods switching profiles) or disappears.
    private func watchMic(_ id: AudioObjectID) {
        micListeners.forEach { $0() }
        micListeners = [
            AudioDevices.listen(id, kAudioDevicePropertyNominalSampleRate) { [weak self] in self?.scheduleRestart() },
            AudioDevices.listen(id, kAudioDevicePropertyDeviceIsAlive) { [weak self] in self?.scheduleRestart() },
        ]
    }

    func updateLatency() {
        CrashReporting.setContext(effects: bypassAll ? [] : effects.filter { !$0.bypassed }.map(\.name),
                                  inputRate: running ? pipeline.inputRate : 0, outputRate: running ? pipeline.outputRate : 0)
        for slot in effects where slot.unit.auAudioUnit.latency > 0 {
            latencyCache[slot.componentKey] = slot.unit.auAudioUnit.latency
        }
        guard running else { latencyMs = 0; return }
        let fx = bypassAll ? [] : effects.map(\.unit)
        latencyMs = pipeline.estimatedLatency(effects: fx) * 1000
    }

    // MARK: - Plugins

    static func scanEffects() -> [EffectInfo] {
        let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0,
                                             componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        let meter = ComponentKey.make(BuiltIn.meterDesc)
        return AVAudioUnitComponentManager.shared().components(matching: desc)
            .filter { ComponentKey.make($0.audioComponentDescription) != meter }
            .map(EffectInfo.init)
            .sorted { (rank($0), $0.manufacturer, $0.name) < (rank($1), $1.manufacturer, $1.name) }
    }

    /// Voxat's built-in effect first, Apple's last.
    private static func rank(_ e: EffectInfo) -> Int {
        e.manufacturer == NoiseRemoval.maker ? 0 : e.manufacturer == "Apple" ? 2 : 1
    }

    /// Loads a brand-new plugin instance and records its defaults.
    private func loadUnit(_ desc: AudioComponentDescription) async throws -> AVAudioUnit {
        let key = ComponentKey.make(desc)
        guard !crashedPlugins.contains(key) else { throw PluginCrashedError() }
        // Plugins load in-process: if one kills Voxat while loading, the marker survives the crash and
        // the next launch skips that plugin instead of crashing again (see `crashedPlugins`).
        PluginLoadGuard.begin(key)
        defer { PluginLoadGuard.end(key) }
        let unit = try await AVAudioUnit.instantiate(with: desc, options: [])
        // Reject units that can't process mono, since connecting them would crash the engine.
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        try unit.auAudioUnit.inputBusses[0].setFormat(mono)
        try unit.auAudioUnit.outputBusses[0].setFormat(mono)
        if factoryStates[key] == nil { factoryStates[key] = PlistState.encode(unit.auAudioUnit.fullState) }
        return unit
    }

    private func takeFromPool(_ key: String) -> AVAudioUnit? {
        guard var list = unitPool[key], let pooled = list.popLast() else { return nil }
        unitPool[key] = list
        return pooled.unit
    }

    private func returnToPool(_ unit: AVAudioUnit) {
        unitPool[ComponentKey.make(unit.audioComponentDescription), default: []].append(PooledUnit(unit: unit, since: Date()))
        if poolTimer == nil {
            poolTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                MainActor.assumeIsolated { AppModel.shared.evictIdleUnits() }
            }
        }
    }

    private func evictIdleUnits() {
        let cutoff = Date().addingTimeInterval(-Self.poolIdleLimit)
        for key in unitPool.keys {
            unitPool[key]?.removeAll { $0.since < cutoff }
        }
        unitPool = unitPool.filter { !$0.value.isEmpty }
    }

    /// Applies a config's saved settings (or the plugin defaults) to an instance.
    private func apply(_ cfg: EffectConfig, to unit: AVAudioUnit) {
        if let state = PlistState.decode(cfg.state ?? factoryStates[cfg.componentKey]) {
            unit.auAudioUnit.fullState = state
        }
        unit.auAudioUnit.shouldBypassEffect = cfg.bypassed
    }

    private func makeSlot(_ cfg: EffectConfig, _ unit: AVAudioUnit) -> EffectSlot {
        apply(cfg, to: unit)
        latencyCache[cfg.componentKey] = unit.auAudioUnit.latency
        return EffectSlot(id: cfg.id, unit: unit, name: cfg.name, manufacturer: cfg.maker, bypassed: cfg.bypassed)
    }

    /// Makes sure the pool holds a spare instance for every effect in `profile`, loading only what's missing.
    /// Spares are separate from the live chain so a new profile can run alongside it during a crossfade.
    private func preload(_ profile: Profile) async {
        var have: [String: Int] = unitPool.mapValues(\.count)
        for cfg in profile.effects {
            if have[cfg.componentKey, default: 0] > 0 {
                have[cfg.componentKey]! -= 1
            } else if let unit = try? await loadUnit(cfg.desc) {
                returnToPool(unit)
            }
        }
    }

    // MARK: - Profiles

    var activeProfile: Profile? { profiles.first { $0.id == activeProfileID } }
    func profile(_ id: UUID) -> Profile? { profiles.first { $0.id == id } }
    private func index(of id: UUID) -> Int? { profiles.firstIndex { $0.id == id } }
    func isActive(_ id: UUID) -> Bool { id == activeProfileID }

    /// Copies the live chain's plugin settings back into the active profile.
    private func syncActiveProfile() {
        guard let i = index(of: activeProfileID) else { return }
        for k in profiles[i].effects.indices {
            guard let slot = effects.first(where: { $0.id == profiles[i].effects[k].id }) else { continue }
            profiles[i].effects[k].bypassed = slot.bypassed
            if let state = PlistState.encode(slot.unit.auAudioUnit.fullState) { profiles[i].effects[k].state = state }
        }
    }

    /// The profile to switch to once the current switch finishes (rapid clicks: the last one wins).
    private var queuedProfileID: UUID?

    func activateProfile(_ id: UUID) {
        if switchingTo != nil { queuedProfileID = id; return }
        guard id != activeProfileID, let target = profile(id) else { return }
        switchingTo = id
        syncActiveProfile()
        closePluginWindows()
        Task {
            // Not running: nothing to keep audible, so the live instances can be reused directly.
            if !running { effects.forEach { returnToPool($0.unit) }; effects = [] }
            await preload(target)              // slow part happens while audio keeps flowing

            var slots: [EffectSlot] = []
            for cfg in target.effects {
                guard let unit = takeFromPool(cfg.componentKey) else {
                    statusMessage = "\(cfg.name) couldn't be loaded."
                    continue
                }
                slots.append(makeSlot(cfg, unit))
            }

            if running {
                do {
                    try pipeline.crossfade(to: slots.map(\.unit)) { [weak self] completed in
                        self?.finishSwitch(to: id, slots: slots, restart: !completed)
                    }
                    return
                } catch {
                    // Fall back to a hard switch (brief gap).
                }
                finishSwitch(to: id, slots: slots, restart: true)
            } else {
                finishSwitch(to: id, slots: slots, restart: false)
            }
        }
    }

    private func finishSwitch(to id: UUID, slots: [EffectSlot], restart needsRestart: Bool) {
        let old = effects
        effects = slots
        activeProfileID = id
        UserDefaults.standard.set(id.uuidString, forKey: "activeProfileID")
        // A profile page in the window always shows the active profile (e.g. after a menu bar switch).
        if case .profile? = UIState.shared.selection, queuedProfileID == nil { UIState.shared.selection = .profile(id) }
        if needsRestart && running { restart() }
        old.forEach { returnToPool($0.unit) }   // only after the old engine let go of them
        updateLatency()
        switchingTo = nil
        save()
        if let next = queuedProfileID {
            queuedProfileID = nil
            activateProfile(next)
        }
    }

    @discardableResult
    func createProfile() -> UUID {
        let used = Set(profiles.map(\.color))
        let color = ProfileColor.allCases.first { !used.contains($0) } ?? .teal
        var name = "New Profile"
        var n = 2
        while profiles.contains(where: { $0.name == name }) { name = "New Profile \(n)"; n += 1 }
        let p = Profile(name: name, color: color)
        profiles.append(p)
        save(sync: false)
        return p.id
    }

    @discardableResult
    func duplicateProfile(_ id: UUID) -> UUID? {
        if isActive(id) { syncActiveProfile() }
        guard let i = index(of: id) else { return nil }
        let copy = profiles[i].duplicated()
        profiles.insert(copy, at: i + 1)
        save(sync: false)
        return copy.id
    }

    func deleteProfile(_ id: UUID) {
        guard let p = profile(id), !p.isDefault else { return }
        if isActive(id), let def = profiles.first(where: \.isDefault) {
            activateProfile(def.id)
            Task {
                while switchingTo != nil { try? await Task.sleep(for: .milliseconds(50)) }
                profiles.removeAll { $0.id == id }
                save(sync: false)
            }
        } else {
            profiles.removeAll { $0.id == id }
            save(sync: false)
        }
    }

    func renameProfile(_ id: UUID, _ name: String) {
        guard let i = index(of: id) else { return }
        profiles[i].name = name
        save(sync: false)
    }

    func setSymbol(_ id: UUID, _ symbol: String) {
        guard let i = index(of: id) else { return }
        profiles[i].symbol = symbol
        save(sync: false)
    }

    func setColor(_ id: UUID, _ color: ProfileColor) {
        guard let i = index(of: id) else { return }
        profiles[i].color = color
        save(sync: false)
    }

    // MARK: - Chain editing (any profile)

    func addEffect(_ info: EffectInfo, to profileID: UUID, at position: Int? = nil) {
        Task {
            let desc = info.component.audioComponentDescription
            let key = ComponentKey.make(desc)
            let unit: AVAudioUnit
            do {
                if let pooled = takeFromPool(key) { unit = pooled } else { unit = try await loadUnit(desc) }
            } catch {
                statusMessage = "\(info.name) can't be used (it needs mono support)."
                return
            }
            guard let i = index(of: profileID) else { returnToPool(unit); return }
            let cfg = EffectConfig(desc: desc, name: info.name, maker: info.manufacturer)
            let at = min(position ?? profiles[i].effects.count, profiles[i].effects.count)
            profiles[i].effects.insert(cfg, at: at)
            latencyCache[key] = unit.auAudioUnit.latency
            if isActive(profileID) {
                effects.insert(makeSlot(cfg, unit), at: min(at, effects.count))
                chainChanged()
            } else {
                returnToPool(unit)              // stays warm for when this profile is used
                save()
            }
        }
    }

    func removeEffect(_ effectID: UUID, from profileID: UUID) {
        guard let i = index(of: profileID) else { return }
        profiles[i].effects.removeAll { $0.id == effectID }
        if isActive(profileID), let slot = effects.first(where: { $0.id == effectID }) {
            pluginWindows[effectID]?.close()
            pluginWindows[effectID] = nil
            effects.removeAll { $0.id == effectID }
            chainChanged()
            returnToPool(slot.unit)
        } else {
            save()
        }
    }

    /// Moves an effect to where `targetID` is (drag and drop).
    func moveEffect(_ effectID: UUID, onto targetID: UUID, in profileID: UUID) {
        guard effectID != targetID, let i = index(of: profileID),
              let from = profiles[i].effects.firstIndex(where: { $0.id == effectID }),
              let to = profiles[i].effects.firstIndex(where: { $0.id == targetID }) else { return }
        moveEffect(in: profileID, from: from, to: to)
    }

    func moveEffect(_ effectID: UUID, by offset: Int, in profileID: UUID) {
        guard let i = index(of: profileID),
              let from = profiles[i].effects.firstIndex(where: { $0.id == effectID }) else { return }
        let to = from + offset
        guard profiles[i].effects.indices.contains(to) else { return }
        moveEffect(in: profileID, from: from, to: to)
    }

    private func moveEffect(in profileID: UUID, from: Int, to: Int) {
        guard let i = index(of: profileID) else { return }
        let item = profiles[i].effects.remove(at: from)
        profiles[i].effects.insert(item, at: to)
        if isActive(profileID) {
            let order = profiles[i].effects.map(\.id)
            effects.sort { (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0) }
            chainChanged()
        } else {
            save()
        }
    }

    func setBypass(_ effectID: UUID, in profileID: UUID, _ bypassed: Bool) {
        guard let i = index(of: profileID), let k = profiles[i].effects.firstIndex(where: { $0.id == effectID }) else { return }
        profiles[i].effects[k].bypassed = bypassed
        if isActive(profileID), let slot = effects.first(where: { $0.id == effectID }) {
            slot.bypassed = bypassed
            updateLatency()
        }
        save()
    }

    func slot(for effectID: UUID) -> EffectSlot? { effects.first { $0.id == effectID } }

    enum EffectStatus { case ok, loading, missing, failed, crashed }

    func status(of cfg: EffectConfig, in profileID: UUID) -> EffectStatus {
        if !availableEffects.contains(where: { ComponentKey.make($0.component.audioComponentDescription) == cfg.componentKey }) {
            return .missing
        }
        if crashedPlugins.contains(cfg.componentKey) { return .crashed }
        guard isActive(profileID), slot(for: cfg.id) == nil else { return .ok }
        return chainLoading || switchingTo != nil ? .loading : .failed
    }

    /// Clears a plugin's crash mark and loads it into the active chain again.
    func retryPlugin(_ key: String) {
        crashedPlugins.remove(key)
        PluginLoadGuard.forget(key)
        guard let profile = activeProfile else { return }
        Task {
            for cfg in profile.effects where cfg.componentKey == key && slot(for: cfg.id) == nil {
                guard let unit = try? await loadUnit(cfg.desc) else {
                    statusMessage = "\(cfg.name) couldn't be loaded."
                    continue
                }
                guard isActive(profile.id), let order = self.profile(profile.id)?.effects.map(\.id) else {
                    returnToPool(unit); continue
                }
                effects.append(makeSlot(cfg, unit))
                effects.sort { (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0) }
                chainChanged()
            }
        }
    }

    /// Swaps a broken (or any) effect for another, in the same place.
    func replaceEffect(_ effectID: UUID, in profileID: UUID, with info: EffectInfo) {
        guard let i = index(of: profileID), let k = profiles[i].effects.firstIndex(where: { $0.id == effectID }) else { return }
        removeEffect(effectID, from: profileID)
        addEffect(info, to: profileID, at: k)
    }

    func latencyMs(of cfg: EffectConfig) -> Double? {
        if let slot = slot(for: cfg.id) { return slot.latencyMs }
        return latencyCache[cfg.componentKey].map { $0 * 1000 }
    }

    func editEffect(_ effectID: UUID) {
        if let slot = slot(for: effectID) { openEditor(slot) }
    }

    private func chainChanged() {
        if running { restart() }
        updateLatency()
        save()
    }

    private func closePluginWindows() {
        pluginWindows.values.forEach { $0.close() }
        pluginWindows.removeAll()
    }

    func openEditor(_ slot: EffectSlot) {
        if let w = pluginWindows[slot.id] {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        slot.unit.auAudioUnit.requestViewController { [weak self] vc in
            Task { @MainActor in
                guard let self else { return }
                guard let vc else {
                    self.statusMessage = "\(slot.name) has no editor window."
                    return
                }
                var size = vc.preferredContentSize
                if size.width < 10 || size.height < 10 { size = vc.view.frame.size }
                if size.width < 10 || size.height < 10 { size = NSSize(width: 600, height: 400) }
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                      backing: .buffered, defer: false)
                window.title = "\(slot.name) — Voxat"
                window.contentViewController = vc
                window.setContentSize(size)
                window.isReleasedWhenClosed = false
                window.center()
                self.pluginWindows[slot.id] = window
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                    Task { @MainActor in
                        AppModel.shared.pluginWindows[slot.id] = nil
                        AppModel.shared.saveChain()
                        AppModel.shared.updateLatency()
                    }
                }
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: - Persistence

    private static var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voxat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var profilesURL: URL { supportDir.appendingPathComponent("profiles.plist") }
    private static var legacyChainURL: URL { supportDir.appendingPathComponent("chain.plist") }

    /// Kept for existing call sites (quit, timer, plugin window close).
    func saveChain() { save() }

    func save(sync: Bool = true) {
        guard !profiles.isEmpty else { return }
        if sync { syncActiveProfile() }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(ProfilesFile(profiles: profiles, activeProfileID: activeProfileID))
            try data.write(to: Self.profilesURL, options: .atomic)
        } catch {
            NSLog("Voxat: failed to save profiles: \(error)")
        }
    }

    private func restoreProfiles() async {
        if let data = try? Data(contentsOf: Self.profilesURL),
           let file = try? PropertyListDecoder().decode(ProfilesFile.self, from: data), !file.profiles.isEmpty {
            profiles = file.profiles
            activeProfileID = file.activeProfileID
        } else {
            profiles = [Profile(name: "Default", color: .teal, isDefault: true, effects: legacyOrStarterChain())]
            activeProfileID = profiles[0].id
        }
        if !profiles.contains(where: \.isDefault) { profiles[0].isDefault = true }
        if profile(activeProfileID) == nil { activeProfileID = profiles.first(where: \.isDefault)!.id }

        var slots: [EffectSlot] = []
        chainLoading = true
        defer { chainLoading = false }
        for cfg in activeProfile?.effects ?? [] {
            if let unit = try? await loadUnit(cfg.desc) {
                slots.append(makeSlot(cfg, unit))
            } else {
                statusMessage = "\(cfg.name) couldn't be loaded."
            }
        }
        effects = slots
        save(sync: false)
    }

    /// Migrates the pre-profiles chain.plist, or starts with Clear if it's installed.
    private func legacyOrStarterChain() -> [EffectConfig] {
        if let data = try? Data(contentsOf: Self.legacyChainURL),
           let items = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] {
            return items.compactMap { item in
                guard let type = item["type"] as? UInt32, let sub = item["subtype"] as? UInt32,
                      let man = item["manufacturer"] as? UInt32 else { return nil }
                let desc = AudioComponentDescription(componentType: type, componentSubType: sub, componentManufacturer: man,
                                                     componentFlags: 0, componentFlagsMask: 0)
                return EffectConfig(desc: desc, name: item["name"] as? String ?? "Effect", maker: item["maker"] as? String ?? "",
                                    bypassed: item["bypassed"] as? Bool ?? false,
                                    state: PlistState.encode(item["state"] as? [String: Any]))
            }
        }
        if let clear = availableEffects.first(where: { ($0.manufacturer.contains("Supertone") || $0.name.contains("Antinode")) && $0.name.contains("Clear") }) {
            return [EffectConfig(desc: clear.component.audioComponentDescription, name: clear.name, maker: clear.manufacturer)]
        }
        // No Clear: the built-in DeepFilterNet noise removal.
        if availableEffects.contains(where: { ComponentKey.make($0.component.audioComponentDescription) == NoiseRemoval.key }) {
            return [EffectConfig(desc: NoiseRemoval.desc, name: NoiseRemoval.name, maker: NoiseRemoval.maker)]
        }
        return []
    }
}

struct PluginCrashedError: Error {}

/// Remembers which plugins were loading when Voxat last died. Persisted synchronously, since the
/// crash can come right after `begin`.
enum PluginLoadGuard {
    private static let loadingKey = "pluginsLoading"
    private static let crashedKey = "pluginsCrashed"

    static func begin(_ key: String) { update(loadingKey) { $0.insert(key) } }
    static func end(_ key: String) { update(loadingKey) { $0.remove(key) } }
    static func forget(_ key: String) { update(crashedKey) { $0.remove(key) } }

    /// At launch: anything still marked as loading crashed us. Moves it to the crashed list.
    static func crashedAtLastRun() -> Set<String> {
        let d = UserDefaults.standard
        let stuck = Set(d.stringArray(forKey: loadingKey) ?? [])
        let crashed = Set(d.stringArray(forKey: crashedKey) ?? []).union(stuck)
        d.removeObject(forKey: loadingKey)
        d.set(Array(crashed), forKey: crashedKey)
        if !stuck.isEmpty { NSLog("Voxat: skipping plugins that crashed while loading: \(stuck)") }
        return crashed
    }

    private static func update(_ defaultsKey: String, _ change: (inout Set<String>) -> Void) {
        let d = UserDefaults.standard
        var set = Set(d.stringArray(forKey: defaultsKey) ?? [])
        change(&set)
        d.set(Array(set), forKey: defaultsKey)
        d.synchronize()
    }
}
