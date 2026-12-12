// Records from the "Denoise Mic" virtual device (what apps hear) and reports level + dropouts.
// Usage: swift tools/record-mic.swift [seconds=6] [out.wav]
// Note: Clear outputs exact digital silence between words, with smooth fades; a dropout from the
// pipeline is an abrupt cut. Inspect the edges of any gap before calling it a bug.
import AVFoundation
import CoreAudio

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
let seconds = args.count > 1 ? Double(args[1]) ?? 6 : 6
let outPath = args.count > 2 ? args[2] : FileManager.default.temporaryDirectory.appendingPathComponent("denoise-mic.wav").path

func device(uid: String) -> AudioObjectID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var id = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafeMutablePointer(to: &cfUID) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
    }
    return status == noErr && id != 0 ? id : nil
}

func run() {
    guard var mic = device(uid: "DenoiseMic_UID") else { print("Denoise Mic device not found (driver installed?)"); exit(1) }
    let engine = AVAudioEngine()
    AudioUnitSetProperty(engine.inputNode.audioUnit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &mic, 4)
    let fmt = engine.inputNode.outputFormat(forBus: 0)
    var samples: [Float] = []
    samples.reserveCapacity(Int(seconds * fmt.sampleRate))
    let lock = NSLock()
    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in
        let p = buf.floatChannelData![0]
        lock.lock(); samples.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(buf.frameLength))); lock.unlock()
    }
    try! engine.start()
    Thread.sleep(forTimeInterval: seconds)
    engine.stop()

    lock.lock(); let s = samples; lock.unlock()
    let rate = fmt.sampleRate
    let peak = s.map(abs).max() ?? 0
    let rms = sqrt(s.reduce(0) { $0 + Double($1 * $1) } / Double(max(s.count, 1)))
    print(String(format: "%.2fs @ %.0f Hz · peak %.1f dBFS · rms %.1f dBFS", Double(s.count) / rate, rate,
                 20 * log10(max(Double(peak), 1e-9)), 20 * log10(max(rms, 1e-9))))
    // Runs of exact zeros >= 0.5 ms after the first sound.
    var gaps: [(Double, Double)] = []
    if let first = s.firstIndex(where: { $0 != 0 }) {
        var start: Int?
        for i in first..<s.count {
            if s[i] == 0 { if start == nil { start = i } } else if let st = start {
                if i - st >= Int(rate / 2000) { gaps.append((Double(st) / rate, Double(i - st) / rate * 1000)) }
                start = nil
            }
        }
        print(String(format: "first audio at %.3fs", Double(first) / rate))
    } else {
        print("all silent: is Denoise running?")
    }
    print("exact-zero gaps:", gaps.isEmpty ? "none" : gaps.map { String(format: "%.3fs (%.0f ms)", $0.0, $0.1) }.joined(separator: ", "))

    let out = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!, frameCapacity: AVAudioFrameCount(s.count))!
    out.frameLength = AVAudioFrameCount(s.count)
    s.withUnsafeBufferPointer { out.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
    let file = try! AVAudioFile(forWriting: URL(fileURLWithPath: outPath), settings: out.format.settings)
    try! file.write(from: out)
    print("wrote", outPath)
}
run()
