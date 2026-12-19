import Foundation

// The contract between the senses (audio analysis) and the light (renderer).
// One value per rendered frame. Plain data, copied by value. All fields 0...1 unless noted.
struct Features {
    var presence: Float = 0   // is there music at all? slow: rises ~1.5 s, falls ~6 s
    var level: Float = 0      // loudness, auto-gained so output volume doesn't matter; fast attack, ~0.3 s release
    var bass: Float = 0       // 30-150 Hz energy envelope (auto-gained)
    var mid: Float = 0        // 150 Hz-2 kHz
    var treble: Float = 0     // 2-12 kHz
    var kick: Float = 0       // low-band onset envelope: jumps to the hit's strength, decays (tau ~0.2 s)
    var kickHit: Float = 0    // impulse: strength of a low-band onset that landed in THIS frame, else 0
    var snap: Float = 0       // mid/high-band onset envelope (snares, hats, plucks), tau ~0.1 s
    var centroid: Float = 0.5 // timbral brightness on a log-frequency scale: 0 dark, 1 bright
    var hue: Float = 0        // tonal centre as an angle on the circle of fifths, 0..<1, wraps; drifts over seconds
    var clarity: Float = 0    // how tonal the harmony is (chroma concentration): 0 atonal, 1 one clear key
    var order: Float = 0      // signal vs noise right now: 1 - spectral flatness, smoothed ~0.5 s
}

extension Features {
    /// A hand-written score that exercises every feature with no audio, for judging the renderer alone.
    /// Same sections as Synth: 0-4 silence | 4-12 calm chord | 12-24 groove, 120 BPM | 24-28 key change
    /// | 28-32 noise | 32+ silence. Assumes it is stepped at 60 frames per second.
    static func scripted(at time: Double) -> Features {
        let t = Float(time)
        func ramp(_ a: Float, _ b: Float) -> Float { min(max((t - a) / (b - a), 0), 1) }
        var f = Features()
        f.presence = t < 32 ? ramp(4, 6.5) : exp(-(t - 32) / 4)
        guard t >= 4, t < 32 else { return f }
        let groove = t >= 12 && t < 28, noise = t >= 28
        let frame = Int((time * 60).rounded()) - 12 * 60          // frames since the groove began
        let sinceKick = groove ? Float(frame % 30) / 60 : 9       // kicks land every 30 frames
        let sinceSnap = groove ? Float((frame + 15) % 30) / 60 : 9
        f.kick = groove ? 0.9 * exp(-sinceKick / 0.2) : 0
        f.kickHit = groove && frame % 30 == 0 ? 0.9 : 0
        f.snap = groove ? 0.7 * exp(-sinceSnap / 0.1) : (noise ? 0.4 : 0)
        f.level = noise ? 0.8 : (groove ? 0.55 + 0.25 * f.kick : 0.35 * ramp(4, 7))
        f.bass = groove ? 0.35 + 0.6 * f.kick : (noise ? 0.5 : 0.15)
        f.mid = noise ? 0.7 : 0.45
        f.treble = noise ? 0.85 : (groove ? 0.25 + 0.5 * f.snap : 0.1)
        f.centroid = noise ? 0.8 : (groove ? 0.5 : 0.3)
        f.hue = 0.33 * ramp(24, 25.5)
        f.clarity = noise ? 0.1 : 0.8
        f.order = noise ? 0.1 : (groove ? 0.75 : 0.9)
        return f
    }
}
