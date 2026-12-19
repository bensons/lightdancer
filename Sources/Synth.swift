import Foundation

/// Deterministic test music, mono. Sections are listed in Features.scripted(at:).
/// Stateless: every sample is a pure function of its index, so render() can continue anywhere.
final class Synth {
    static let sampleRate = 48_000.0
    private var pos = 0

    /// The next `count` samples, continuing from where the last call stopped.
    func render(count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        for j in 0..<count { out[j] = Synth.sample(pos + j) }
        pos += count
        return out
    }

    // A minor (A3 C4 E4) and F sharp major (F#4 A#4 C#5, above the 200 Hz floor of the chroma), each note as two slightly detuned sines.
    private static let minor: [Double] = [220.0, 261.63, 329.63]
    private static let major: [Double] = [369.99, 466.16, 554.37]
    // Hat: 16 fixed partials between 5 and 10 kHz.
    private static let hat: [(f: Double, ph: Double)] = (1...16).map { (k: Int) -> (f: Double, ph: Double) in
        let x = Double(k)
        let fr = (x * 0.618034).truncatingRemainder(dividingBy: 1)
        let pr = (x * 0.754878).truncatingRemainder(dividingBy: 1)
        return (f: 5000 + 5000 * fr, ph: 2 * Double.pi * pr)
    }

    /// Uniform in [-1, 1), from an integer hash.
    private static func noise(_ i: Int) -> Float {
        var x = UInt64(truncatingIfNeeded: i) &* 0x9E37_79B9_7F4A_7C15
        x ^= x >> 29; x = x &* 0xBF58_476D_1CE4_E5B9; x ^= x >> 32
        return Float(x >> 40) / 8_388_608 - 1
    }

    private static func sample(_ i: Int) -> Float {
        let t = Double(i) / sampleRate
        guard t >= 4, t < 32 else { return 0 }
        if t >= 28 { return 0.25 * noise(i) }
        var s = 0.0
        // Pad: 2 s fade-in, half-second crossfade to F sharp major at 24 s, short fade-out at 28 s.
        let gain = min(1, (t - 4) / 2) * min(1, (28 - t) / 0.05)
        let toMajor = min(1, max(0, (t - 24) / 0.5))
        func chord(_ fs: [Double]) -> Double {
            fs.reduce(0) { $0 + 0.02 * (sin(2 * .pi * $1 * t) + 0.5 * sin(2 * .pi * ($1 + 0.35) * t)) }
        }
        s += gain * ((1 - toMajor) * chord(minor) + (toMajor > 0 ? toMajor * chord(major) : 0))
        guard t >= 12 else { return Float(s) }
        // Groove: 120 BPM from exactly 12.0 s.
        let g = t - 12, beat = floor(g / 0.5), tk = g - 0.5 * beat
        s += 0.28 * exp(-tk / 0.06) * sin(2 * .pi * (45 * tk + 65 * 0.03 * (1 - exp(-tk / 0.03))))
        let th = tk - 0.25                                       // off-beat hat, 40 ms
        if th >= 0, th < 0.04 {
            let env = exp(-th / 0.012) * min(1, (0.04 - th) / 0.005)
            s += 0.012 * env * hat.reduce(0) { $0 + sin(2 * .pi * $1.f * th + $1.ph) }
        }
        let tb = g.truncatingRemainder(dividingBy: 2)            // bass, once a bar
        s += 0.1 * (1 - exp(-tb / 0.005)) * exp(-tb / 0.8) * sin(2 * .pi * (t < 24 ? 55.0 : 46.25) * tb)
        return Float(s)
    }
}
