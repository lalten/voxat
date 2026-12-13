import AVFoundation

/// The "audio diff" of a test recording: the original and processed takes, time-aligned, reduced to
/// peaks for drawing, plus how much the background and the voice changed.
struct TestAnalysis: Equatable {
    /// Peak level per column, 0...1 on a dB scale (so quiet noise is visible), original and processed.
    let rawPeaks: [Float]
    let processedPeaks: [Float]
    let duration: Double
    /// dB change in the quietest stretches of the original (background). nil = silenced entirely.
    let backgroundChange: Double?
    /// dB change in the loudest stretches of the original (your voice).
    let voiceChange: Double?
    /// False when the take is basically silence, so the numbers would mean nothing.
    let hasSpeech: Bool

    static let columns = 260

    /// Shifts the processed take back by the chain's delay (measured, not assumed), and trims both
    /// to the overlapping part, so the diff and A/B playback line up sample for sample.
    static func align(raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer) -> (raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer) {
        let n = Int(min(raw.frameLength, processed.frameLength))
        let rate = raw.format.sampleRate
        let lag = measureLag(raw.floatChannelData![0], processed.floatChannelData![0], count: n, rate: rate)
        let length = max(0, n - lag)
        func copy(_ src: UnsafePointer<Float>, offset: Int) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: raw.format, frameCapacity: AVAudioFrameCount(max(length, 1)))!
            b.frameLength = AVAudioFrameCount(length)
            if length > 0 { b.floatChannelData![0].update(from: src + offset, count: length) }
            return b
        }
        return (copy(raw.floatChannelData![0], offset: 0), copy(processed.floatChannelData![0], offset: lag))
    }

    /// Delay of `processed` behind `raw`, in frames: the best match of their 1 ms loudness
    /// envelopes over 0–400 ms. Clear's gating zeros the noise but keeps the speech shape.
    private static func measureLag(_ raw: UnsafePointer<Float>, _ proc: UnsafePointer<Float>, count: Int, rate: Double) -> Int {
        let hop = max(1, Int(rate / 1000))
        let m = count / hop
        guard m > 50 else { return 0 }
        func envelope(_ x: UnsafePointer<Float>) -> [Float] {
            (0..<m).map { i in
                var s: Float = 0
                for j in 0..<hop { s += abs(x[i * hop + j]) }
                return s
            }
        }
        let a = envelope(raw), b = envelope(proc)
        var best = 0, bestScore = -Float.infinity
        for lag in 0...min(400, m / 2) {
            var score: Float = 0
            for i in 0..<(m - lag) { score += a[i] * b[i + lag] }
            if score > bestScore { bestScore = score; best = lag }
        }
        return best * hop
    }

    static func analyze(raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer) -> TestAnalysis {
        let n = Int(min(raw.frameLength, processed.frameLength))
        let r = raw.floatChannelData![0], p = processed.floatChannelData![0]
        let rate = raw.format.sampleRate

        func db(_ v: Float) -> Float { 20 * log10(max(v, 1e-6)) }
        func norm(_ v: Float) -> Float { max(0, min(1, (db(v) + 66) / 60)) }
        func peaks(_ x: UnsafePointer<Float>) -> [Float] {
            let per = max(1, n / columns)
            return (0..<columns).map { c in
                var m: Float = 0
                let start = c * per
                for i in start..<min(n, start + per) { m = max(m, abs(x[i])) }
                return norm(m)
            }
        }

        // 20 ms RMS windows; classify windows by the *original*'s loudness, compare both takes there.
        let win = max(1, Int(rate * 0.02))
        let windows = n / win
        var rawPow = [Double](repeating: 0, count: windows), procPow = rawPow
        for w in 0..<windows {
            var a = 0.0, b = 0.0
            for i in (w * win)..<((w + 1) * win) {
                a += Double(r[i] * r[i]); b += Double(p[i] * p[i])
            }
            rawPow[w] = a / Double(win); procPow[w] = b / Double(win)
        }
        let sorted = rawPow.sorted()
        func change(where keep: (Double) -> Bool) -> Double? {
            var a = 0.0, b = 0.0
            for w in 0..<windows where keep(rawPow[w]) { a += rawPow[w]; b += procPow[w] }
            guard a > 0 else { return 0 }
            guard b > a * 1e-8 else { return nil }   // below -80 dB of the original: silenced
            return 10 * log10(b / a)
        }
        let quiet = sorted.isEmpty ? 0 : sorted[sorted.count / 4]
        let loud = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * 85 / 100)]
        let speechLevel = 10 * log10(max(loud, 1e-12))

        return TestAnalysis(rawPeaks: peaks(r), processedPeaks: peaks(p),
                            duration: Double(n) / rate,
                            backgroundChange: change { $0 <= quiet },
                            voiceChange: change { $0 >= loud },
                            hasSpeech: speechLevel > -50 && loud > quiet * 4)   // voice ≥ 6 dB over the quietest stretches
    }
}

/// One recorded test: both takes, what produced them, and the diff.
struct TestTake: Identifiable {
    var id = UUID()
    let profileName: String
    let icon: String
    let color: ProfileColor
    /// The effects that were on, e.g. "Clear → AUNBandEQ".
    let chain: String
    let date: Date
    let buffers: (raw: AVAudioPCMBuffer, processed: AVAudioPCMBuffer)
    let analysis: TestAnalysis
}

/// Takes on disk: Application Support/Voxat/Takes/<id>/{original,processed}.wav + take.plist.
enum TakeStore {
    private struct Info: Codable {
        let profileName: String, icon: String, color: ProfileColor, chain: String, date: Date
    }

    static func save(_ take: TestTake, in root: URL) {
        let dir = root.appendingPathComponent(take.id.uuidString)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, buf) in [("original", take.buffers.raw), ("processed", take.buffers.processed)] {
                let file = try AVAudioFile(forWriting: dir.appendingPathComponent("\(name).wav"), settings: buf.format.settings)
                try file.write(from: buf)
            }
            let info = Info(profileName: take.profileName, icon: take.icon, color: take.color, chain: take.chain, date: take.date)
            try PropertyListEncoder().encode(info).write(to: dir.appendingPathComponent("take.plist"))
        } catch {
            NSLog("Voxat: couldn't save test take: \(error)")
        }
    }

    /// Newest first, at most `limit`; older folders are deleted.
    static func load(from root: URL, limit: Int) -> [TestTake] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var takes: [TestTake] = []
        for dir in dirs {
            guard let id = UUID(uuidString: dir.lastPathComponent),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("take.plist")),
                  let info = try? PropertyListDecoder().decode(Info.self, from: data),
                  let raw = read(dir.appendingPathComponent("original.wav")),
                  let processed = read(dir.appendingPathComponent("processed.wav")) else {
                try? FileManager.default.removeItem(at: dir)   // incomplete or unreadable
                continue
            }
            takes.append(TestTake(id: id, profileName: info.profileName, icon: info.icon, color: info.color,
                                  chain: info.chain, date: info.date, buffers: (raw, processed),
                                  analysis: TestAnalysis.analyze(raw: raw, processed: processed)))
        }
        takes.sort { $0.date > $1.date }
        for old in takes.dropFirst(limit) { delete(old.id, in: root) }
        return Array(takes.prefix(limit))
    }

    static func delete(_ id: UUID, in root: URL) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString))
    }

    private static func read(_ url: URL) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil else { return nil }
        return buf
    }
}

extension TestAnalysis {
    static func format(_ change: Double?, removedText: String) -> String {
        guard let change else { return removedText }
        let rounded = Int(change.rounded())
        return rounded == 0 ? "±0 dB" : String(format: "%+d dB", rounded).replacingOccurrences(of: "-", with: "−")
    }
}
