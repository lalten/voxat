import AVFoundation
import AudioToolbox
import SwiftUI
import Synchronization

// Voxat's own small effects (Gain, Limiter). Registered in-process like Noise Removal, so they use the
// normal picker, chain, pool, profile storage and editor window.

private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

enum BuiltIn {
    static let gainDesc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("gain"),
                                                    componentManufacturer: fourCC("Voxt"), componentFlags: 0, componentFlagsMask: 0)
    static let limiterDesc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("lmtr"),
                                                       componentManufacturer: fourCC("Voxt"), componentFlags: 0, componentFlagsMask: 0)

    /// Internal: the pipeline puts one after each effect to meter it. Hidden from the picker.
    static let meterDesc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC("metr"),
                                                     componentManufacturer: fourCC("Voxt"), componentFlags: 0, componentFlagsMask: 0)

    private static var registered = false
    static func register() {
        guard !registered else { return }
        registered = true
        NoiseRemoval.register()
        AUAudioUnit.registerSubclass(GainUnit.self, as: gainDesc, name: "\(NoiseRemoval.maker): Gain", version: 1)
        AUAudioUnit.registerSubclass(LimiterUnit.self, as: limiterDesc, name: "\(NoiseRemoval.maker): Limiter", version: 1)
        AUAudioUnit.registerSubclass(MeterUnit.self, as: meterDesc, name: "\(NoiseRemoval.maker): Meter", version: 1)
    }

    /// Icon for an effect card / picker row.
    static func symbol(name: String, maker: String) -> String {
        guard maker == NoiseRemoval.maker else { return "waveform" }
        switch name {
        case "Gain": return "speaker.wave.2.fill"
        case "Limiter": return "rectangle.compress.vertical"
        default: return "waveform.badge.minus"
        }
    }
}

// MARK: - Shared plumbing

protocol SimpleKernel: AnyObject {
    var latency: TimeInterval { get }
    func prepare(rate: Double, maxFrames: Int)
    func set(_ address: AUParameterAddress, _ value: Float)
    func get(_ address: AUParameterAddress) -> Float
    /// Realtime: no allocation, locks or ObjC. `src` and `dst` may be the same buffer.
    func process(_ src: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>, _ n: Int, bypass: Bool)
}

/// Mono in, mono out, any sample rate. Parameters are saved in `fullState` by identifier.
class SimpleUnit: AUAudioUnit {
    let kernel: SimpleKernel
    let params: [AUParameter]
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    private var tree: AUParameterTree!
    private let io = RenderIO()

    /// Subclasses return their kernel and parameters (with default values set).
    class func make() -> (SimpleKernel, [AUParameter]) { fatalError("override make()") }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        (kernel, params) = Self.make()
        for p in params { kernel.set(p.address, p.value) }
        try super.init(componentDescription: componentDescription, options: options)
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: mono)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: mono)])
        maximumFramesToRender = 4096
        tree = AUParameterTree.createTree(withChildren: params)
        tree.implementorValueObserver = { [kernel] p, v in kernel.set(p.address, v) }
        tree.implementorValueProvider = { [kernel] p in kernel.get(p.address) }
    }

    static func param(_ id: String, _ name: String, _ address: AUParameterAddress, _ min: Float, _ max: Float,
                      _ unit: AudioUnitParameterUnit) -> AUParameter {
        AUParameterTree.createParameter(withIdentifier: id, name: name, address: address, min: min, max: max, unit: unit,
                                        unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable],
                                        valueStrings: nil, dependentParameters: nil)
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var parameterTree: AUParameterTree? { get { tree } set {} }
    override var latency: TimeInterval { kernel.latency }
    override var canProcessInPlace: Bool { true }
    override var shouldBypassEffect: Bool {
        get { io.bypass.load(ordering: .relaxed) }
        set { io.bypass.store(newValue, ordering: .relaxed) }
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            for p in params { state[p.identifier] = p.value }
            return state
        }
        set {
            super.fullState = newValue
            for p in params { if let v = (newValue?[p.identifier] as? NSNumber)?.floatValue { p.value = v } }
        }
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let inFmt = inputs[0].format, outFmt = outputs[0].format
        guard inFmt.channelCount == 1, outFmt.channelCount == 1, inFmt.sampleRate == outFmt.sampleRate else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        io.allocate(Int(maximumFramesToRender))
        kernel.prepare(rate: outFmt.sampleRate, maxFrames: Int(maximumFramesToRender))
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let k = kernel, io = io
        return { flags, timestamp, frames, _, output, _, pull in
            guard let pull else { return kAudioUnitErr_NoConnection }
            let list = io.list
            list.pointee.mNumberBuffers = 1
            list.pointee.mBuffers.mNumberChannels = 1
            list.pointee.mBuffers.mDataByteSize = frames * 4
            list.pointee.mBuffers.mData = UnsafeMutableRawPointer(io.buffer)
            let status = pull(flags, timestamp, frames, 0, list)
            guard status == noErr else { return status }
            guard let src = list.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                return kAudioUnitErr_InvalidParameter
            }
            let out = UnsafeMutableAudioBufferListPointer(output)
            if out[0].mData == nil { out[0].mData = list.pointee.mBuffers.mData }
            out[0].mDataByteSize = frames * 4
            k.process(src, out[0].mData!.assumingMemoryBound(to: Float.self), Int(frames),
                      bypass: io.bypass.load(ordering: .relaxed))
            return noErr
        }
    }

}

/// Render-thread state, kept in a plain class so the render block never touches the AUAudioUnit.
final class RenderIO: @unchecked Sendable {
    let bypass = Atomic<Bool>(false)
    let list: UnsafeMutablePointer<AudioBufferList> = .allocate(capacity: 1)
    private(set) var buffer: UnsafeMutablePointer<Float> = .allocate(capacity: 1)

    func allocate(_ frames: Int) {
        buffer.deallocate()
        buffer = .allocate(capacity: frames)
    }

    deinit { list.deallocate(); buffer.deallocate() }
}

// MARK: - Gain

final class GainUnit: SimpleUnit {
    override class func make() -> (SimpleKernel, [AUParameter]) {
        let gain = param("gain", "Gain", 0, -24, 24, .decibels)
        gain.value = 0
        return (GainKernel(), [gain])
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        let vc = NSHostingController(rootView: GainEditor(param: ParameterModel(params[0])))
        vc.preferredContentSize = vc.view.fittingSize
        completionHandler(vc)
    }
}

final class GainKernel: SimpleKernel {
    private let db = Atomic<Float>(0)
    private var current: Float = 1
    private var step: Float = 0.001
    var latency: TimeInterval { 0 }

    func prepare(rate: Double, maxFrames: Int) {
        current = pow(10, db.load(ordering: .relaxed) / 20)
        step = Float(1 - exp(-1 / (0.02 * rate)))   // ~20 ms glide, so moving the slider never clicks
    }
    func set(_ a: AUParameterAddress, _ v: Float) { db.store(v, ordering: .relaxed) }
    func get(_ a: AUParameterAddress) -> Float { db.load(ordering: .relaxed) }

    func process(_ src: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>, _ n: Int, bypass: Bool) {
        let target: Float = bypass ? 1 : pow(10, db.load(ordering: .relaxed) / 20)
        var g = current
        for i in 0..<n {
            g += (target - g) * step
            dst[i] = src[i] * g
        }
        current = g
    }
}

// MARK: - Limiter

final class LimiterUnit: SimpleUnit {
    override class func make() -> (SimpleKernel, [AUParameter]) {
        let ceiling = param("ceiling", "Ceiling", 0, -12, 0, .decibels)
        let release = param("release", "Release", 1, 20, 500, .milliseconds)
        ceiling.value = -1
        release.value = 100
        return (LimiterKernel(), [ceiling, release])
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        let vc = NSHostingController(rootView: LimiterEditor(
            ceiling: ParameterModel(params[0]), release: ParameterModel(params[1]),
            kernel: kernel as! LimiterKernel))
        vc.preferredContentSize = vc.view.fittingSize
        completionHandler(vc)
    }
}

/// Look-ahead peak limiter: the gain starts dropping 1.5 ms before a peak arrives, so it's caught
/// without clipping; a final clamp guarantees the ceiling. Latency = the look-ahead.
final class LimiterKernel: SimpleKernel {
    private let ceilingDB = Atomic<Float>(-1)
    private let releaseMs = Atomic<Float>(100)
    /// Current gain reduction in dB (≥ 0), for the editor's meter.
    let reduction = Atomic<Float>(0)

    private var delay: UnsafeMutablePointer<Float> = .allocate(capacity: 1)
    private var look = 1, pos = 0
    private var env: Float = 1
    private var attack: Float = 0.5
    private var rate = 48000.0
    private(set) var latency: TimeInterval = 0

    func prepare(rate: Double, maxFrames: Int) {
        self.rate = rate
        look = max(1, Int(0.0015 * rate))
        delay.deallocate()
        delay = .allocate(capacity: look)
        delay.initialize(repeating: 0, count: look)
        pos = 0
        env = 1
        attack = Float(1 - exp(-1 / (Double(look) / 4)))   // reaches the target well within the look-ahead
        latency = Double(look) / rate
    }

    func set(_ a: AUParameterAddress, _ v: Float) {
        if a == 0 { ceilingDB.store(v, ordering: .relaxed) } else { releaseMs.store(v, ordering: .relaxed) }
    }
    func get(_ a: AUParameterAddress) -> Float {
        a == 0 ? ceilingDB.load(ordering: .relaxed) : releaseMs.load(ordering: .relaxed)
    }

    func process(_ src: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>, _ n: Int, bypass: Bool) {
        let ceiling = pow(10, ceilingDB.load(ordering: .relaxed) / 20)
        let rel = Float(1 - exp(-1 / (Double(releaseMs.load(ordering: .relaxed)) * 0.001 * rate)))
        var minEnv: Float = 1
        for i in 0..<n {
            let x = src[i]
            let delayed = delay[pos]
            delay[pos] = x
            pos += 1
            if pos == look { pos = 0 }
            // Loudest sample in the look-ahead window (the delay line now holds exactly it).
            var peak: Float = 0
            for j in 0..<look { peak = max(peak, abs(delay[j])) }
            let target = peak > ceiling ? ceiling / peak : 1
            env += (target - env) * (target < env ? attack : rel)
            minEnv = min(minEnv, env)
            if bypass {
                dst[i] = delayed       // keep the same delay so toggling doesn't jump in time
            } else {
                dst[i] = max(-ceiling, min(ceiling, delayed * env))
            }
        }
        reduction.store(bypass ? 0 : -20 * log10(max(minEnv, 1e-6)), ordering: .relaxed)
    }

    deinit { delay.deallocate() }
}

// MARK: - Meter (internal)

final class MeterUnit: SimpleUnit {
    override class func make() -> (SimpleKernel, [AUParameter]) { (MeterKernel(), []) }
}

final class MeterKernel: SimpleKernel {
    private let peak = AtomicFloat()
    var latency: TimeInterval { 0 }
    func prepare(rate: Double, maxFrames: Int) {}
    func set(_ a: AUParameterAddress, _ v: Float) {}
    func get(_ a: AUParameterAddress) -> Float { 0 }

    func process(_ src: UnsafePointer<Float>, _ dst: UnsafeMutablePointer<Float>, _ n: Int, bypass: Bool) {
        var m: Float = 0
        for i in 0..<n { m = max(m, abs(src[i])) }
        if src != UnsafePointer(dst) { dst.update(from: src, count: n) }
        if m > peak.value { peak.value = m }
    }

    /// Main thread: peak since the last call.
    func take() -> Float { let v = peak.value; peak.value = 0; return v }
}

// MARK: - Editors

struct GainEditor: View {
    @StateObject var param: ParameterModel
    init(param: ParameterModel) { _param = StateObject(wrappedValue: param) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            EditorHeader(symbol: BuiltIn.symbol(name: "Gain", maker: NoiseRemoval.maker), title: "Gain",
                         subtitle: "Makes your voice louder or quieter.")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Gain")
                    Spacer()
                    Text(String(format: "%+.1f dB", param.value).replacingOccurrences(of: "-", with: "−")).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $param.value, in: -24...24) {
                    EmptyView()
                } minimumValueLabel: { Text("−24").font(.caption) } maximumValueLabel: { Text("+24").font(.caption) }
                HStack {
                    Text("Add a Limiter after it if you boost a lot.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") { param.value = 0 }.controlSize(.small).disabled(param.value == 0)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

struct LimiterEditor: View {
    @StateObject var ceiling: ParameterModel
    @StateObject var release: ParameterModel
    @StateObject private var meter: ReductionMeter

    init(ceiling: ParameterModel, release: ParameterModel, kernel: LimiterKernel) {
        _ceiling = StateObject(wrappedValue: ceiling)
        _release = StateObject(wrappedValue: release)
        _meter = StateObject(wrappedValue: ReductionMeter(kernel))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            EditorHeader(symbol: BuiltIn.symbol(name: "Limiter", maker: NoiseRemoval.maker), title: "Limiter",
                         subtitle: "Stops loud moments from clipping. Put it last in the chain.")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Ceiling")
                    Spacer()
                    Text(String(format: "%.1f dB", ceiling.value).replacingOccurrences(of: "-", with: "−")).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $ceiling.value, in: -12...0)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Release")
                    Spacer()
                    Text("\(Int(release.value.rounded())) ms").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $release.value, in: 20...500)
                Text("How fast the level comes back after a peak. Shorter is louder, longer is smoother.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Reduction")
                    Spacer()
                    Text(meter.db < 0.1 ? "—" : String(format: "−%.1f dB", meter.db))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                GeometryReader { g in
                    ZStack(alignment: .trailing) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule().fill(Color.orange.gradient)
                            .frame(width: g.size.width * CGFloat(min(meter.db, 12) / 12))
                    }
                }
                .frame(height: 6)
                .animation(.linear(duration: 0.08), value: meter.db)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

struct EditorHeader: View {
    let symbol: String, title: String, subtitle: String
    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, color: mint, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// Polls the limiter's gain reduction at 30 Hz with a falling peak hold.
final class ReductionMeter: ObservableObject {
    @Published var db: Float = 0
    private var timer: Timer?

    init(_ kernel: LimiterKernel) {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = kernel.reduction.load(ordering: .relaxed)
            let next = max(now, self.db - 0.4)
            if abs(next - self.db) > 0.01 { self.db = next }
        }
    }

    deinit { timer?.invalidate() }
}
