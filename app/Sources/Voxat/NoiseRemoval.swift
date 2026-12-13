import AVFoundation
import AudioToolbox
import CDeepFilter
import SwiftUI
import Synchronization

// Built-in noise removal, powered by DeepFilterNet (Hendrik Schröter et al., MIT/Apache-2.0):
// https://github.com/Rikorose/DeepFilterNet
//
// Registered in-process as an Audio Unit, so it shows up in the effect picker and goes through the
// same chain, pool, crossfade and editor code as third-party plugins.

private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

enum NoiseRemoval {
    static let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("dfn3"),
                                                componentManufacturer: fourCC("Voxt"), componentFlags: 0, componentFlagsMask: 0)
    static let name = "Noise Removal"
    static let maker = "Voxat"
    static var key: String { ComponentKey.make(desc) }
    static var modelURL: URL? { Bundle.main.url(forResource: "DeepFilterNet3_onnx", withExtension: "tar.gz") }
    static let creditURL = URL(string: "https://github.com/Rikorose/DeepFilterNet")!

    private static var registered = false
    static func register() {
        guard !registered, modelURL != nil else { return }
        registered = true
        AUAudioUnit.registerSubclass(NoiseRemovalUnit.self, as: desc, name: "\(maker): \(name)", version: 1)
    }
}

final class NoiseRemovalUnit: AUAudioUnit {
    private let kernel: NoiseKernel
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    private var tree: AUParameterTree!
    let strength: AUParameter

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        guard let model = NoiseRemoval.modelURL, let st = df_create(model.path, 100) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization))
        }
        kernel = NoiseKernel(state: st)
        strength = AUParameterTree.createParameter(
            withIdentifier: "strength", name: "Strength", address: 0, min: 0, max: 100, unit: .percent,
            unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: nil, dependentParameters: nil)
        try super.init(componentDescription: componentDescription, options: options)

        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: mono)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: mono)])
        maximumFramesToRender = 4096

        tree = AUParameterTree.createTree(withChildren: [strength])
        tree.implementorValueObserver = { [kernel] _, value in kernel.strength.store(value, ordering: .relaxed) }
        tree.implementorValueProvider = { [kernel] _ in kernel.strength.load(ordering: .relaxed) }
        strength.value = 100
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var parameterTree: AUParameterTree? { get { tree } set {} }
    override var latency: TimeInterval { kernel.latency }
    override var canProcessInPlace: Bool { true }

    override var shouldBypassEffect: Bool {
        get { kernel.bypass.load(ordering: .relaxed) }
        set { kernel.bypass.store(newValue, ordering: .relaxed) }
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state["strength"] = strength.value
            return state
        }
        set {
            super.fullState = newValue
            if let v = (newValue?["strength"] as? NSNumber)?.floatValue { strength.value = v }
        }
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let inFmt = inputs[0].format, outFmt = outputs[0].format
        guard inFmt.channelCount == 1, outFmt.channelCount == 1, inFmt.sampleRate == outFmt.sampleRate else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        kernel.prepare(rate: outFmt.sampleRate, maxFrames: Int(maximumFramesToRender))
    }

    override func deallocateRenderResources() {
        kernel.release()
        super.deallocateRenderResources()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let k = kernel
        return { flags, timestamp, frames, _, output, _, pull in
            guard let pull else { return kAudioUnitErr_NoConnection }
            let n = Int(frames)
            let inList = k.inputList
            inList.pointee.mNumberBuffers = 1
            inList.pointee.mBuffers.mNumberChannels = 1
            inList.pointee.mBuffers.mDataByteSize = frames * 4
            inList.pointee.mBuffers.mData = UnsafeMutableRawPointer(k.inputBuffer)
            let status = pull(flags, timestamp, frames, 0, inList)
            guard status == noErr else { return status }
            guard let src = inList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                return kAudioUnitErr_InvalidParameter
            }
            let out = UnsafeMutableAudioBufferListPointer(output)
            if out[0].mData == nil { out[0].mData = inList.pointee.mBuffers.mData }
            out[0].mDataByteSize = frames * 4
            k.process(src, out[0].mData!.assumingMemoryBound(to: Float.self), n)
            return noErr
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        let vc = NSHostingController(rootView: NoiseRemovalEditor(param: ParameterModel(strength)))
        vc.preferredContentSize = NSSize(width: 440, height: 250)
        completionHandler(vc)
    }

    deinit { kernel.free() }
}

/// The realtime part. Pointers only: no allocation, locks or ObjC on the render thread.
final class NoiseKernel: @unchecked Sendable {
    let strength = Atomic<Float>(100)
    let bypass = Atomic<Bool>(false)
    private(set) var latency: TimeInterval = 0

    private var state: OpaquePointer?
    private let hop: Int
    private var appliedStrength: Float = -1
    private var rate = 48000.0

    let inputList: UnsafeMutablePointer<AudioBufferList> = .allocate(capacity: 1)
    private(set) var inputBuffer: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    // 48 kHz frames waiting for the model, and processed audio waiting to go out (at the engine rate).
    private var inFifo: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    private var outFifo: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    private var scratch: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    private var frameOut: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    private var inCount = 0, outCount = 0, fifoCap = 0
    // Only when the mic isn't 48 kHz (AirPods: 24/16 kHz): engine rate ↔ the model's 48 kHz.
    private var up: SincResampler?
    private var down: SincResampler?

    init(state: OpaquePointer) {
        self.state = state
        hop = Int(df_get_frame_length(state))
    }

    func prepare(rate: Double, maxFrames: Int) {
        release()
        self.rate = rate
        let ratio = 48000 / rate
        fifoCap = hop * 4 + Int(Double(maxFrames) * max(ratio, 1)) * 2 + 4096
        inputBuffer = .allocate(capacity: maxFrames)
        inFifo = .allocate(capacity: fifoCap)
        outFifo = .allocate(capacity: fifoCap)
        scratch = .allocate(capacity: fifoCap)
        frameOut = .allocate(capacity: hop)
        // Prefill the output so it never runs dry: one model hop, plus what the resamplers hold back.
        var prefill = Int((Double(hop) / ratio).rounded(.up))
        if rate != 48000 {
            up = SincResampler(from: rate, to: 48000, capacity: fifoCap)
            down = SincResampler(from: 48000, to: rate, capacity: fifoCap)
            prefill += SincResampler.halfTaps * 2 + 4
        }
        outFifo.initialize(repeating: 0, count: prefill)
        outCount = prefill
        inCount = 0
        // The model itself delays by its window plus two frames of lookahead (1440 samples ≈ 30 ms).
        latency = Double(prefill) / rate + Double(3 * hop) / 48000
    }

    func release() {
        inputBuffer.deallocate(); inFifo.deallocate(); outFifo.deallocate(); scratch.deallocate(); frameOut.deallocate()
        inputBuffer = .allocate(capacity: 1); inFifo = .allocate(capacity: 1); outFifo = .allocate(capacity: 1)
        scratch = .allocate(capacity: 1); frameOut = .allocate(capacity: 1)
        up = nil; down = nil
        inCount = 0; outCount = 0
    }

    func free() {
        release()
        if let state { df_free(state) }
        state = nil
        inputList.deallocate()
    }

    func process(_ src: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>, _ n: Int) {
        guard let state else { if src != dst { dst.update(from: src, count: n) }; return }
        let s = strength.load(ordering: .relaxed)
        if s != appliedStrength {
            appliedStrength = s
            // 100% = remove everything; lower keeps some room sound (max reduction 0–40 dB).
            df_set_atten_lim(state, s >= 99.5 ? 100 : s * 0.4)
        }

        // Into the 48 kHz model queue.
        if let up {
            inCount += up.process(src, n, into: inFifo + inCount, capacity: fifoCap - inCount)
        } else {
            let m = min(n, fifoCap - inCount)
            (inFifo + inCount).update(from: src, count: m)
            inCount += m
        }

        // Run the model on every full hop.
        var used = 0
        while inCount - used >= hop {
            df_process_frame(state, inFifo + used, frameOut)
            used += hop
            if let down {
                outCount += down.process(frameOut, hop, into: outFifo + outCount, capacity: fifoCap - outCount)
            } else {
                let m = min(hop, fifoCap - outCount)
                (outFifo + outCount).update(from: frameOut, count: m)
                outCount += m
            }
        }
        if used > 0 {
            inCount -= used
            if inCount > 0 { inFifo.update(from: inFifo + used, count: inCount) }
        }

        // Bypass still runs the model (keeps it warm, no click when turning it back on).
        if bypass.load(ordering: .relaxed) {
            if src != dst { dst.update(from: src, count: n) }
            let take = min(n, outCount)
            outCount -= take
            if outCount > 0 { outFifo.update(from: outFifo + take, count: outCount) }
            return
        }

        let take = min(n, outCount)
        dst.update(from: outFifo, count: take)
        if take < n { (dst + take).update(repeating: 0, count: n - take) }
        outCount -= take
        if outCount > 0 { outFifo.update(from: outFifo + take, count: outCount) }
    }
}

/// Streaming windowed-sinc resampler (Blackman, 32 taps, 512 phases). Realtime-safe after init.
final class SincResampler {
    static let halfTaps = 16
    private static let phases = 512
    private let step: Double
    private let table: UnsafeMutablePointer<Float>
    private let buf: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var count: Int
    private var pos: Double

    init(from inRate: Double, to outRate: Double, capacity: Int) {
        let h = Self.halfTaps, taps = 2 * h, phases = Self.phases
        step = inRate / outRate
        let cutoff = 0.97 * min(1, outRate / inRate)
        table = .allocate(capacity: (phases + 1) * taps)
        for p in 0...phases {
            let frac = Double(p) / Double(phases)
            for k in 0..<taps {
                let d = Double(k - h + 1) - frac
                let x = cutoff * d
                let sinc = abs(x) < 1e-9 ? 1 : sin(.pi * x) / (.pi * x)
                let w = abs(d) >= Double(h) ? 0 : 0.42 + 0.5 * cos(.pi * d / Double(h)) + 0.08 * cos(2 * .pi * d / Double(h))
                table[p * taps + k] = Float(cutoff * sinc * w)
            }
        }
        self.capacity = capacity
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
        count = h          // h zeros of history
        pos = Double(h)
    }

    deinit { table.deallocate(); buf.deallocate() }

    /// Pushes `n` input samples, writes as many outputs as are ready. Returns how many.
    func process(_ src: UnsafePointer<Float>, _ n: Int, into dst: UnsafeMutablePointer<Float>, capacity dstCap: Int) -> Int {
        let h = Self.halfTaps, taps = 2 * h, phases = Self.phases
        let m = min(n, capacity - count)
        (buf + count).update(from: src, count: m)
        count += m
        var produced = 0
        while pos + Double(h) < Double(count), produced < dstCap {
            let i = Int(pos)
            let f = (pos - Double(i)) * Double(phases)
            let p = Int(f)
            let a = Float(f - Double(p))
            let row0 = table + p * taps, row1 = row0 + taps
            let base = buf + (i - h + 1)
            var sum: Float = 0
            for k in 0..<taps {
                sum += base[k] * (row0[k] + a * (row1[k] - row0[k]))
            }
            dst[produced] = sum
            produced += 1
            pos += step
        }
        let drop = Int(pos) - h
        if drop > 0 {
            count -= drop
            buf.update(from: buf + drop, count: count)
            pos -= Double(drop)
        }
        return produced
    }
}

// MARK: - Editor

final class ParameterModel: ObservableObject {
    let param: AUParameter
    @Published var value: Float { didSet { if param.value != value { param.value = value } } }
    private var token: AUParameterObserverToken?

    init(_ param: AUParameter) {
        self.param = param
        value = param.value
        token = param.token(byAddingParameterObserver: { [weak self] _, v in
            DispatchQueue.main.async { if self?.value != v { self?.value = v } }
        })
    }

    deinit { if let token { param.removeParameterObserver(token) } }
}

struct NoiseRemovalEditor: View {
    @StateObject var param: ParameterModel

    init(param: ParameterModel) { _param = StateObject(wrappedValue: param) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: "waveform.badge.minus", color: mint, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Noise Removal").font(.title3.weight(.semibold))
                    Text("Keeps your voice, removes fans, keyboards, traffic and room noise.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Strength")
                    Spacer()
                    Text(param.value >= 99.5 ? "Full" : "\(Int(param.value.rounded()))%")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $param.value, in: 0...100)
                Text("Lower it to keep some of the room’s sound.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 4) {
                Text("Powered by")
                Link("DeepFilterNet", destination: NoiseRemoval.creditURL)
                Text("by Hendrik Schröter et al. · MIT/Apache-2.0")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(width: 440)
    }
}
