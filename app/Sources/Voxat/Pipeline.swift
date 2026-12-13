import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

enum PipelineError: LocalizedError {
    case driverMissing
    case noComponent
    case coreAudio(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case .driverMissing: return "Voxat Mic driver is not installed."
        case .noComponent: return "Could not find the system audio I/O component."
        case .coreAudio(let s, let what): return "\(what) failed (\(s))."
        }
    }
}

@inline(__always)
private func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw PipelineError.coreAudio(status, what) }
}

/// mic (AUHAL) -> effect chain (AVAudioEngine, realtime manual rendering) -> ring buffer
///   -> drift-compensating resampler -> hidden "Voxat Mic Feed" device -> "Voxat Mic" input.
final class Pipeline: @unchecked Sendable {
    static let maxFrames = 4096
    static let preferredOutputRate = 48000.0
    static let ioBufferFrames: UInt32 = 256

    // Stats, read by the UI.
    let inputPeak = AtomicFloat()
    let outputPeak = AtomicFloat()
    let correctionPPM = AtomicFloat()
    let bufferedMs = AtomicFloat()
    let underruns = Atomic<Int>(0)
    let bypassAll = Atomic<Bool>(false)

    private(set) var inputRate = 48000.0
    private(set) var outputRate = 48000.0
    private(set) var isRunning = false
    private(set) var bufferLatency = 0.0   // seconds of buffering we add

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?

    // Realtime buffers.
    private let micBuf = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let procBuf = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private var micFrames = 0
    private let ring = RingBuffer(capacityPowerOfTwo: 1 << 15)

    // Processing engine.
    // Two engine slots so a new profile can warm up and crossfade in while the current one plays.
    private var engines: [AVAudioEngine?] = [nil, nil]
    private var slotEffects: [[AVAudioUnit]] = [[], []]
    /// A hidden pass-through meter after each effect, per slot (same order as the effects).
    private var slotMeters: [[MeterKernel]] = [[], []]
    private var render0: AVAudioEngineManualRenderingBlock?
    private var render1: AVAudioEngineManualRenderingBlock?
    private let processingEnabled = Atomic<Bool>(false)
    private let inRender = Atomic<Bool>(false)

    // Crossfade state machine. `current` is the slot apps hear.
    // 0 = single engine · 1 = next warming up (rendered, muted) · 2 = fading · 3 = done, only next audible.
    private let current = Atomic<Int>(0)
    private let xfState = Atomic<Int>(0)
    private var warmupLeft = 0          // mic thread only, once armed
    private var fadePos = 0
    private var fadeLen = 1
    private let nextBuf = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private var xfCompletion: ((Bool) -> Void)?
    private var xfTimer: Timer?
    var isCrossfading: Bool { xfCompletion != nil }

    // Test recording: raw mic + processed signal, written by the mic thread.
    private var recRaw: UnsafeMutablePointer<Float>?
    private var recProc: UnsafeMutablePointer<Float>?
    private var recCapacity = 0
    private let recPos = Atomic<Int>(0)
    private let recording = Atomic<Bool>(false)

    // Resampler / drift controller state (output thread only).
    private var h0: Float = 0, h1: Float = 0, h2: Float = 0, h3: Float = 0
    private var phase = 0.0
    private var baseStep = 1.0
    private var priming = true
    private var smoothedErr = 0.0
    private var integral = 0.0
    private var targetFill = 512

    init() {
        micBuf.initialize(repeating: 0, count: Self.maxFrames)
        nextBuf.initialize(repeating: 0, count: Self.maxFrames)
        procBuf.initialize(repeating: 0, count: Self.maxFrames)
    }

    deinit {
        stop()
        recRaw?.deallocate()
        recProc?.deallocate()
        micBuf.deallocate()
        procBuf.deallocate()
        nextBuf.deallocate()
    }

    // MARK: - Lifecycle

    func start(micID: AudioObjectID, effects: [AVAudioUnit]) throws {
        stop()
        guard let feedID = AudioDevices.device(uid: AudioDevices.feedUID) else { throw PipelineError.driverMissing }

        inputRate = AudioDevices.nominalSampleRate(micID)
        if inputRate <= 0 { inputRate = 48000 }
        if AudioDevices.nominalSampleRate(feedID) != Self.preferredOutputRate {
            AudioDevices.setNominalSampleRate(feedID, Self.preferredOutputRate)
        }
        outputRate = AudioDevices.nominalSampleRate(feedID)
        if outputRate <= 0 { outputRate = Self.preferredOutputRate }

        do {
            try buildEngine(effects: effects, slot: 0)
            current.store(0, ordering: .sequentiallyConsistent)
            xfState.store(0, ordering: .sequentiallyConsistent)
            processingEnabled.store(true, ordering: .sequentiallyConsistent)
            let out = try makeOutputUnit(device: feedID)
            outputUnit = out
            let inp = try makeInputUnit(device: micID)
            inputUnit = inp

            let micBlock = Double(Self.bufferFrameSize(micID))
            let outBlock = Double(Self.bufferFrameSize(feedID))
            baseStep = inputRate / outputRate
            targetFill = Int(micBlock + outBlock * baseStep + inputRate * 0.003)
            bufferLatency = Double(targetFill) / inputRate + micBlock / inputRate + outBlock / outputRate
            resetResampler()
            underruns.store(0, ordering: .relaxed)

            try check(AudioOutputUnitStart(out), "Start output")
            try check(AudioOutputUnitStart(inp), "Start mic")
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let u = inputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u) }
        if let u = outputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u) }
        inputUnit = nil
        outputUnit = nil
        recording.store(false, ordering: .sequentiallyConsistent)
        teardownEngine()
        isRunning = false
    }

    /// Total added latency: our buffering plus each active plugin's reported latency.
    func estimatedLatency(effects: [AVAudioUnit]) -> Double {
        bufferLatency + effects.filter { !$0.auAudioUnit.shouldBypassEffect }.reduce(0) { $0 + $1.auAudioUnit.latency }
    }

    /// Main thread: each effect's output peak since the last call, for the chain apps hear.
    func takeEffectPeaks() -> [Float] {
        slotMeters[current.load(ordering: .relaxed)].map { $0.take() }
    }

    // MARK: - Engine

    private func buildEngine(effects: [AVAudioUnit], slot: Int) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1)!
        let e = AVAudioEngine()
        try e.enableManualRenderingMode(.realtime, format: fmt, maximumFrameCount: AVAudioFrameCount(Self.maxFrames))

        let mic = micBuf
        let src = AVAudioSourceNode(format: fmt) { [unowned self] _, _, frameCount, abl in
            let dst = UnsafeMutableAudioBufferListPointer(abl)[0].mData!.assumingMemoryBound(to: Float.self)
            let want = Int(frameCount)
            let n = min(want, self.micFrames)
            dst.update(from: mic, count: n)
            if n < want { (dst + n).update(repeating: 0, count: want - n) }
            return noErr
        }
        e.attach(src)
        var prev: AVAudioNode = src
        var meters: [MeterKernel] = []
        for fx in effects {
            e.attach(fx)
            e.connect(prev, to: fx, format: fmt)
            prev = fx
            let meter = AVAudioUnitEffect(audioComponentDescription: BuiltIn.meterDesc)
            if let k = (meter.auAudioUnit as? MeterUnit)?.kernel as? MeterKernel {
                e.attach(meter)
                e.connect(prev, to: meter, format: fmt)
                prev = meter
                meters.append(k)
            }
        }
        e.connect(prev, to: e.mainMixerNode, format: fmt)
        try e.start()

        engines[slot] = e
        slotEffects[slot] = effects
        slotMeters[slot] = meters.count == effects.count ? meters : []
        if slot == 0 { render0 = e.manualRenderingBlock } else { render1 = e.manualRenderingBlock }
    }

    /// Stops and detaches one slot. The mic thread must not be able to render it.
    private func destroySlot(_ slot: Int) {
        if slot == 0 { render0 = nil } else { render1 = nil }
        if let e = engines[slot] {
            e.stop()
            for fx in slotEffects[slot] where fx.engine === e { e.detach(fx) }
        }
        slotEffects[slot] = []
        slotMeters[slot] = []
        engines[slot] = nil
    }

    private func teardownEngine() {
        processingEnabled.store(false, ordering: .sequentiallyConsistent)
        while inRender.load(ordering: .sequentiallyConsistent) { usleep(100) }
        destroySlot(0)
        destroySlot(1)
        xfState.store(0, ordering: .sequentiallyConsistent)
        current.store(0, ordering: .sequentiallyConsistent)
        if let done = xfCompletion {
            xfCompletion = nil
            xfTimer?.invalidate(); xfTimer = nil
            DispatchQueue.main.async { done(false) }
        }
    }

    /// Builds `effects` in the idle slot, lets it warm up on live audio, then crossfades to it.
    /// `completion(true)` runs on the main thread once the old chain is gone; `false` if the
    /// pipeline stopped first (the caller should then fall back to a restart).
    func crossfade(to effects: [AVAudioUnit], fade: Double = 0.06, completion: @escaping (Bool) -> Void) throws {
        precondition(Thread.isMainThread)
        guard isRunning, processingEnabled.load(ordering: .sequentiallyConsistent), !isCrossfading else {
            throw PipelineError.coreAudio(-1, "Crossfade")
        }
        let next = 1 - current.load(ordering: .sequentiallyConsistent)
        try buildEngine(effects: effects, slot: next)
        // Warm up long enough for the new chain's lookahead to fill, plus time for models to settle.
        let latency = effects.filter { !$0.auAudioUnit.shouldBypassEffect }.reduce(0) { $0 + $1.auAudioUnit.latency }
        warmupLeft = Int((latency + 0.2) * inputRate)
        fadeLen = max(1, Int(fade * inputRate))
        fadePos = 0
        xfCompletion = completion
        xfState.store(1, ordering: .sequentiallyConsistent)

        xfTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            self?.finishCrossfadeIfDone()
        }
    }

    private func finishCrossfadeIfDone() {
        guard xfState.load(ordering: .sequentiallyConsistent) == 3 else { return }
        // A callback that started before state 3 may still be rendering the old slot; wait it out.
        // Every later callback reads state 3 and touches only the new slot.
        while inRender.load(ordering: .sequentiallyConsistent) { usleep(50) }
        let old = current.load(ordering: .sequentiallyConsistent)
        current.store(1 - old, ordering: .sequentiallyConsistent)
        xfState.store(0, ordering: .sequentiallyConsistent)
        destroySlot(old)
        xfTimer?.invalidate(); xfTimer = nil
        let done = xfCompletion
        xfCompletion = nil
        done?(true)
    }

    // MARK: - AUHAL setup

    private static func makeHAL() throws -> AudioUnit {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw PipelineError.noComponent }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &unit), "Create AUHAL")
        return unit!
    }

    private static func set<T>(_ unit: AudioUnit, _ prop: AudioUnitPropertyID, _ scope: AudioUnitScope,
                               _ element: AudioUnitElement, _ value: T, _ what: String) throws {
        var v = value
        try check(AudioUnitSetProperty(unit, prop, scope, element, &v, UInt32(MemoryLayout<T>.size)), what)
    }

    private static func monoFloat(_ rate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                    mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    }

    private static func setBufferFrameSize(_ device: AudioObjectID, _ frames: UInt32) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = frames
        AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }

    static func bufferFrameSize(_ device: AudioObjectID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = ioBufferFrames
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &v)
        return v
    }

    private func makeInputUnit(device: AudioObjectID) throws -> AudioUnit {
        let u = try Self.makeHAL()
        try Self.set(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "Enable mic input")
        try Self.set(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0), "Disable mic output")
        try Self.set(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device, "Select mic")
        Self.setBufferFrameSize(device, Self.ioBufferFrames)
        try Self.set(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, Self.monoFloat(inputRate), "Mic format")
        try Self.set(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxFrames), "Mic max frames")
        let cb = AURenderCallbackStruct(inputProc: { refCon, flags, ts, _, frames, _ in
            Unmanaged<Pipeline>.fromOpaque(refCon).takeUnretainedValue().handleInput(flags, ts, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.set(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, cb, "Mic callback")
        try check(AudioUnitInitialize(u), "Initialize mic")
        return u
    }

    private func makeOutputUnit(device: AudioObjectID) throws -> AudioUnit {
        let u = try Self.makeHAL()
        try Self.set(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device, "Select virtual device")
        Self.setBufferFrameSize(device, Self.ioBufferFrames)
        try Self.set(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, Self.monoFloat(outputRate), "Virtual device format")
        try Self.set(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxFrames), "Output max frames")
        let cb = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
            Unmanaged<Pipeline>.fromOpaque(refCon).takeUnretainedValue().handleOutput(frames, ioData!)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.set(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, cb, "Output callback")
        try check(AudioUnitInitialize(u), "Initialize output")
        return u
    }

    // MARK: - Realtime: mic thread

    @inline(__always)
    private static func render(_ block: AVAudioEngineManualRenderingBlock?, _ frames: UInt32,
                               into buf: UnsafeMutablePointer<Float>) -> UnsafePointer<Float>? {
        guard let block else { return nil }
        var abl = AudioBufferList(mNumberBuffers: 1,
                                  mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: buf))
        var err: OSStatus = noErr
        guard block(frames, &abl, &err) == .success, let p = abl.mBuffers.mData else { return nil }
        return UnsafePointer(p.assumingMemoryBound(to: Float.self))
    }

    private func handleInput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                             _ ts: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        let n = Int(frames)
        guard n <= Self.maxFrames, let unit = inputUnit else { return noErr }
        var abl = AudioBufferList(mNumberBuffers: 1,
                                  mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: micBuf))
        let status = AudioUnitRender(unit, flags, ts, 1, frames, &abl)
        if status != noErr { return status }
        inputPeak.value = max(inputPeak.value, Self.peak(micBuf, n))

        var out = UnsafePointer(micBuf)
        // While a crossfade is in flight it must keep advancing, so bypass doesn't skip rendering then.
        let bypass = bypassAll.load(ordering: .relaxed)
        if processingEnabled.load(ordering: .sequentiallyConsistent) {
            inRender.store(true, ordering: .sequentiallyConsistent)
            if processingEnabled.load(ordering: .sequentiallyConsistent) {
                micFrames = n
                let state = xfState.load(ordering: .sequentiallyConsistent)
                let cur = current.load(ordering: .sequentiallyConsistent)
                let curRender = cur == 0 ? render0 : render1
                let nextRender = cur == 0 ? render1 : render0
                switch state {
                case 0:
                    if !bypass, let p = Self.render(curRender, frames, into: procBuf) { out = p }
                case 1, 2:
                    let a = Self.render(curRender, frames, into: procBuf)
                    let b = Self.render(nextRender, frames, into: nextBuf)
                    if state == 1 {
                        warmupLeft -= n
                        if warmupLeft <= 0 { xfState.store(2, ordering: .sequentiallyConsistent) }
                        if !bypass, let a { out = a }
                    } else if let a, let b {
                        // Equal-power crossfade from the old chain to the new one.
                        let mixed = procBuf
                        for i in 0..<n {
                            let t = Float(min(1, Double(fadePos + i) / Double(fadeLen))) * .pi / 2
                            mixed[i] = a[i] * cos(t) + b[i] * sin(t)
                        }
                        fadePos += n
                        if fadePos >= fadeLen { xfState.store(3, ordering: .sequentiallyConsistent) }
                        if !bypass { out = UnsafePointer(mixed) }
                    } else {
                        xfState.store(3, ordering: .sequentiallyConsistent)
                    }
                default:
                    if !bypass, let p = Self.render(nextRender, frames, into: nextBuf) { out = p }
                }
            }
            inRender.store(false, ordering: .sequentiallyConsistent)
        }
        ring.write(out, count: n)

        if recording.load(ordering: .acquiring), let raw = recRaw, let proc = recProc {
            let pos = recPos.load(ordering: .relaxed)
            let m = min(n, recCapacity - pos)
            (raw + pos).update(from: micBuf, count: m)
            (proc + pos).update(from: out, count: m)
            recPos.store(pos + m, ordering: .releasing)
            if pos + m >= recCapacity { recording.store(false, ordering: .releasing) }
        }
        return noErr
    }

    // MARK: - Test recording

    var isTestRecording: Bool { recording.load(ordering: .acquiring) }
    var testProgress: Double { recCapacity > 0 ? Double(recPos.load(ordering: .acquiring)) / Double(recCapacity) : 0 }

    /// Starts capturing `seconds` of raw and processed audio. Call on the main thread while running.
    func startTestRecording(seconds: Double) {
        guard isRunning else { return }
        recording.store(false, ordering: .sequentiallyConsistent)
        let cap = Int(seconds * inputRate)
        if cap != recCapacity {
            // The mic thread only touches these while `recording` is true, which it isn't now.
            usleep(20_000)
            recRaw?.deallocate(); recProc?.deallocate()
            recRaw = .allocate(capacity: cap); recProc = .allocate(capacity: cap)
            recCapacity = cap
        }
        recPos.store(0, ordering: .sequentiallyConsistent)
        recording.store(true, ordering: .sequentiallyConsistent)
    }

    func cancelTestRecording() { recording.store(false, ordering: .sequentiallyConsistent) }

    /// The finished (or partial) recording as (raw, processed) buffers.
    func takeTestRecording() -> (raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer)? {
        guard !isTestRecording, let raw = recRaw, let proc = recProc else { return nil }
        let count = recPos.load(ordering: .acquiring)
        guard count > 0 else { return nil }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1)!
        func make(_ src: UnsafeMutablePointer<Float>) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(count))!
            b.frameLength = AVAudioFrameCount(count)
            b.floatChannelData![0].update(from: src, count: count)
            return b
        }
        return (make(raw), make(proc))
    }

    // MARK: - Realtime: virtual device thread

    private func resetResampler() {
        h0 = 0; h1 = 0; h2 = 0; h3 = 0
        phase = 0
        priming = true
        smoothedErr = 0
        integral = 0
        ring.trim(keep: 0)
    }

    private func handleOutput(_ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        let n = Int(frames)
        var avail = ring.available

        if priming {
            if avail >= targetFill {
                priming = false
            } else {
                dst.update(repeating: 0, count: n)
                return noErr
            }
        }

        // Way behind (e.g. after a stall): drop the backlog instead of carrying the delay forever.
        if avail > targetFill * 4 + 1024 {
            ring.trim(keep: targetFill)
            avail = targetFill
            smoothedErr = 0
        }

        // PI controller keeps the buffer around targetFill by nudging the playback rate.
        let err = Double(avail - targetFill) / Double(targetFill)
        smoothedErr += 0.02 * (err - smoothedErr)
        integral = min(max(integral + 2e-7 * smoothedErr, -1e-3), 1e-3)
        let correction = min(max(1e-3 * smoothedErr + integral, -2e-3), 2e-3)
        let step = baseStep * (1 + correction)

        let needed = Int(Double(n) * step + phase) + 2
        if avail < needed {
            underruns.add(1, ordering: .relaxed)
            priming = true
            dst.update(repeating: 0, count: n)
            return noErr
        }

        // 4-point Hermite interpolation between h1 and h2.
        for i in 0..<n {
            while phase >= 1 {
                h0 = h1; h1 = h2; h2 = h3; h3 = ring.pop()
                phase -= 1
            }
            let t = Float(phase)
            let c1 = 0.5 * (h2 - h0)
            let c2 = h0 - 2.5 * h1 + 2 * h2 - 0.5 * h3
            let c3 = 0.5 * (h3 - h0) + 1.5 * (h1 - h2)
            dst[i] = ((c3 * t + c2) * t + c1) * t + h1
            phase += step
        }
        for b in 1..<abl.count {
            abl[b].mData?.copyMemory(from: dst, byteCount: n * 4)
        }

        outputPeak.value = max(outputPeak.value, Self.peak(dst, n))
        correctionPPM.value = Float(correction * 1e6)
        bufferedMs.value = Float(Double(avail) / inputRate * 1000)
        return noErr
    }

    @inline(__always)
    private static func peak(_ p: UnsafePointer<Float>, _ n: Int) -> Float {
        var m: Float = 0
        for i in 0..<n { m = max(m, abs(p[i])) }
        return m
    }
}
