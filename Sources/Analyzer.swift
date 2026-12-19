import Foundation
import Accelerate

/// Spectral-flux onset detector: fires when flux exceeds mean + 2 std of its last second.
private struct OnsetDetector {
    var hist: [Float] = []
    var n = 0, idx = 0
    var since: Float = 9
    var floor: Float = 0.5
    var refractory: Float = 0.1

    mutating func reset(length: Int) { hist = [Float](repeating: 0, count: max(length, 8)); n = 0; idx = 0; since = 9 }

    /// Strength 0...1 of an onset in this hop, else 0.
    mutating func step(_ flux: Float, hopDt: Float, record: Bool) -> Float {
        since += hopDt
        var mean: Float = 0, sd: Float = 0
        if n > 0 {
            for i in 0..<n { mean += hist[i] }
            mean /= Float(n)
            var v: Float = 0
            for i in 0..<n { v += (hist[i] - mean) * (hist[i] - mean) }
            sd = (v / Float(n)).squareRoot()
        }
        var out: Float = 0
        if record, n >= 8, flux > mean + 2 * sd, flux > floor, since >= refractory {
            out = max(0.05, min(1, (flux - mean) / (4 * max(sd, 0.05))))
            since = 0
        }
        if record { hist[idx] = flux; idx = (idx + 1) % hist.count; n = min(n + 1, hist.count) }
        return out
    }
}

/// Peak follower for auto gain: 8 s half-life, floored at -50 dBFS, then ^0.6.
private struct AutoGain {
    var peak: Float = 0
    mutating func norm(_ x: Float, decay: Float) -> Float {
        peak = max(x, peak * decay)
        return powf(x / max(peak, 0.0031623), 0.6)
    }
}

/// Turns mono audio into one Features value per frame.
final class Analyzer {
    private static let N = 2048, hop = 512, half = 1024

    // Shared with the audio thread: only touched under the lock.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let cap = 1 << 19
    private let ring: UnsafeMutablePointer<Float>
    private var written = 0, readPos = 0
    private var ringRate = 0.0
    private var rateChanged = false

    // Render thread only.
    private let scratch: UnsafeMutablePointer<Float>
    private let scratchCap = 1 << 17
    private var pending: [Float] = []
    private var rate = 0.0
    private var starve = 0.0

    private let win = UnsafeMutablePointer<Float>.allocate(capacity: N)
    private let hann = UnsafeMutablePointer<Float>.allocate(capacity: N)
    private let buf = UnsafeMutablePointer<Float>.allocate(capacity: N)
    private let re = UnsafeMutablePointer<Float>.allocate(capacity: half)
    private let im = UnsafeMutablePointer<Float>.allocate(capacity: half)
    private let mag = UnsafeMutablePointer<Float>.allocate(capacity: half)
    private let logPrev = UnsafeMutablePointer<Float>.allocate(capacity: half)
    private let flat = UnsafeMutablePointer<Float>.allocate(capacity: half)
    private let fft: FFTSetup

    // Per-rate tables (rebuilt when the sample rate changes).
    private var binHz = 1.0, hopDt: Float = 0
    private var bass = 0..<1, mid = 0..<1, treble = 0..<1
    private var kickBand = 0..<1, snapBand = 0..<1, centBand = 0..<1, orderBand = 0..<1, chromaBand = 0..<1
    private var log2f = [Float](repeating: 0, count: half)
    private var aPresUp: Float = 0, aPresDn: Float = 0, aCent: Float = 0, aOrder: Float = 0, aTone: Double = 0
    private var dPeak: Float = 0, dLevel: Float = 0, dBand: Float = 0, dKick: Float = 0, dSnap: Float = 0

    // Analysis state.
    private var out = Features()
    private var gLevel = AutoGain(), gBass = AutoGain(), gMid = AutoGain(), gTreble = AutoGain()
    private var kickDet = OnsetDetector(), snapDet = OnsetDetector()
    private var warm = 0
    private var tre = 0.0, tim = 0.0          // smoothed tonal vector
    private var hue: Float = 0
    private var hitThisAdvance: Float = 0
    private let fifths: [(Double, Double)] = (0..<12).map {
        let a = 2 * Double.pi * Double((7 * $0) % 12) / 12
        return (cos(a), sin(a))
    }

    init() {
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        ring = .allocate(capacity: cap); ring.initialize(repeating: 0, count: cap)
        scratch = .allocate(capacity: scratchCap)
        win.initialize(repeating: 0, count: Self.N)
        vDSP_hann_window(hann, vDSP_Length(Self.N), Int32(vDSP_HANN_DENORM))
        logPrev.initialize(repeating: 0, count: Self.half)
        fft = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
        pending.reserveCapacity(1 << 16)
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        [win, hann, buf, re, im, mag, logPrev, flat, scratch, ring].forEach { $0.deallocate() }
        lock.deallocate()
    }

    /// Any thread (the audio thread calls this). Copy only: no analysis here.
    func push(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        guard var src = samples.baseAddress, !samples.isEmpty else { return }
        var n = samples.count
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        if sampleRate != ringRate { ringRate = sampleRate; rateChanged = true; readPos = written }
        if n > cap { src += n - cap; written += n - cap; n = cap }
        let start = written % cap, first = min(n, cap - start)
        memcpy(ring + start, src, first * 4)
        if n > first { memcpy(ring, src + first, (n - first) * 4) }
        written += n
        if written - readPos > cap { readPos = written - cap }
    }

    /// Render thread. Consumes every sample pushed since the last call.
    func advance(dt: Double) -> Features {
        os_unfair_lock_lock(lock)
        let newRate = ringRate, changed = rateChanged
        rateChanged = false
        // After a stall keep only the newest 0.25 s.
        let keep = min(Int(newRate * 0.25), scratchCap)
        if written - readPos > keep { readPos = written - keep }
        let n = written - readPos
        for i in 0..<n { scratch[i] = ring[(readPos + i) % cap] }
        readPos = written
        os_unfair_lock_unlock(lock)

        guard newRate > 0 else { return out }
        if changed || newRate != rate { rebuild(newRate) }
        if n > 0 {
            starve = 0
            pending.append(contentsOf: UnsafeBufferPointer(start: scratch, count: n))
        } else {
            // Nothing is arriving: after 0.25 s let the analysis hear silence so envelopes relax.
            starve += dt
            if starve > 0.25 { pending.append(contentsOf: repeatElement(0, count: Int(dt * rate))) }
        }
        hitThisAdvance = 0
        var used = 0
        pending.withUnsafeBufferPointer { p in
            while p.count - used >= Self.hop { processHop(p.baseAddress! + used); used += Self.hop }
        }
        pending.removeFirst(used)
        var f = out
        f.kickHit = hitThisAdvance
        return f
    }

    private func rebuild(_ r: Double) {
        rate = r
        binHz = r / Double(Self.N)
        hopDt = Float(Double(Self.hop) / r)
        func bins(_ lo: Double, _ hi: Double) -> Range<Int> {
            let a = max(1, min(Self.half - 2, Int((lo / binHz).rounded())))
            let b = max(a + 1, min(Self.half - 1, Int((hi / binHz).rounded())))
            return a..<b
        }
        bass = bins(30, 150); mid = bins(150, 2000); treble = bins(2000, 12000)
        kickBand = bass; snapBand = bins(1500, 12000); centBand = bins(100, 10000)
        orderBand = bins(150, 8000); chromaBand = bins(200, 4000)
        for k in 1..<Self.half { log2f[k] = Float(log2(Double(k) * binHz)) }
        func a(_ tau: Double) -> Float { Float(1 - exp(-Double(hopDt) / tau)) }
        func d(_ tau: Double) -> Float { Float(exp(-Double(hopDt) / tau)) }
        aPresUp = a(1.5); aPresDn = a(6); aCent = a(0.25); aOrder = a(0.5); aTone = 1 - exp(-Double(hopDt) / 2)
        dPeak = Float(pow(0.5, Double(hopDt) / 8)); dLevel = d(0.3); dBand = d(0.2); dKick = d(0.2); dSnap = d(0.1)
        // Clear spectral history; keep the slow envelopes (hue, presence) so a device change does not reset the mood.
        pending.removeAll(keepingCapacity: true)
        win.initialize(repeating: 0, count: Self.N)
        logPrev.initialize(repeating: 0, count: Self.half)
        let len = Int(r / Double(Self.hop))
        kickDet.reset(length: len); kickDet.floor = 0.5; kickDet.refractory = 0.12
        snapDet.reset(length: len); snapDet.floor = 0.5; snapDet.refractory = 0.06
        warm = 4
    }

    private func processHop(_ p: UnsafePointer<Float>) {
        let hop = Self.hop, N = Self.N, half = Self.half
        memmove(win, win + hop, (N - hop) * 4)
        memcpy(win + (N - hop), p, hop * 4)
        var ss: Float = 0
        vDSP_svesq(p, 1, &ss, vDSP_Length(hop))
        let rms = (ss / Float(hop)).squareRoot()
        let active = rms > 0.001                         // -60 dBFS

        // Spectrum: amplitude of a sine is ~1 at its peak bin.
        vDSP_vmul(win, 1, hann, 1, buf, 1, vDSP_Length(N))
        var split = DSPSplitComplex(realp: re, imagp: im)
        buf.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
        vDSP_fft_zrip(fft, &split, 1, 11, FFTDirection(kFFTDirection_Forward))
        vDSP_zvabs(&split, 1, mag, 1, vDSP_Length(half))
        var inv: Float = 1.0 / 1024
        vDSP_vsmul(mag, 1, &inv, mag, 1, vDSP_Length(half))
        mag[0] = 0

        // Presence.
        let target: Float = active ? 1 : 0
        out.presence += (target > out.presence ? aPresUp : aPresDn) * (target - out.presence)

        // Level and bands, auto-gained.
        func energy(_ r: Range<Int>) -> Float {
            var s: Float = 0
            vDSP_svesq(mag + r.lowerBound, 1, &s, vDSP_Length(r.count))
            return s.squareRoot()
        }
        out.level = max(gLevel.norm(active ? rms : 0, decay: dPeak), out.level * dLevel)
        out.bass = max(gBass.norm(active ? energy(bass) : 0, decay: dPeak), out.bass * dBand)
        out.mid = max(gMid.norm(active ? energy(mid) : 0, decay: dPeak), out.mid * dBand)
        out.treble = max(gTreble.norm(active ? energy(treble) : 0, decay: dPeak), out.treble * dBand)

        // Onsets from log-magnitude spectral flux.
        var kf: Float = 0, sf: Float = 0
        for k in 1..<half {
            let l = logf(1 + 50 * mag[k])
            let d = l - logPrev[k]
            logPrev[k] = l
            if d > 0 {
                if kickBand.contains(k) { kf += d }
                if snapBand.contains(k) { sf += d }
            }
        }
        let record = warm == 0
        if warm > 0 { warm -= 1 }
        let kh = kickDet.step(kf, hopDt: hopDt, record: record)
        let sh = snapDet.step(sf, hopDt: hopDt, record: record)
        out.kick = max(out.kick * dKick, kh)
        out.snap = max(out.snap * dSnap, sh)
        hitThisAdvance = max(hitThisAdvance, kh)

        // Centroid: magnitude-weighted mean of log2 frequency, 150 Hz = 0, 6 kHz = 1.
        var num: Float = 0, den: Float = 0
        for k in centBand { num += mag[k] * log2f[k]; den += mag[k] }
        if active, den > 1e-6 {
            let c = (num / den - log2f150) / (log2f6k - log2f150)
            out.centroid += aCent * (min(1, max(0, c)) - out.centroid)
        }

        // Order: 1 - spectral flatness. White noise has flatness ~0.56 (exp(-gamma)); that maps to 0,
        // and the 0.3 power keeps a few-percent flatness (real music) well above noise.
        var ord: Float = 0
        if active {
            let r = orderBand, cnt = Int32(r.count)
            vDSP_vsq(mag + r.lowerBound, 1, flat, 1, vDSP_Length(cnt))
            var eps: Float = 1e-12
            vDSP_vsadd(flat, 1, &eps, flat, 1, vDSP_Length(cnt))
            var arith: Float = 0
            vDSP_meanv(flat, 1, &arith, vDSP_Length(cnt))
            var c = cnt
            vvlogf(flat, flat, &c)
            var geo: Float = 0
            vDSP_meanv(flat, 1, &geo, vDSP_Length(cnt))
            let fl = expf(geo) / arith
            ord = max(0, min(1, 1 - powf(fl / 0.56, 0.3)))
        }
        out.order += aOrder * (ord - out.order)

        // Hue and clarity: pitch classes from spectral peaks, folded onto the circle of fifths.
        updateTone(active: active)
        out.hue = hue
        out.clarity = Float(min(1, 1.6 * (tre * tre + tim * tim).squareRoot()))
    }

    private let log2f150 = Float(log2(150.0)), log2f6k = Float(log2(6000.0))

    private func updateTone(active: Bool) {
        var tr = 0.0, ti = 0.0
        var have = false
        if active {
            var maxm: Float = 0
            for k in chromaBand { maxm = max(maxm, mag[k]) }
            var c = [Double](repeating: 0, count: 12)
            var total = 0.0
            for k in chromaBand where mag[k] > 0.1 * maxm && mag[k] > mag[k - 1] && mag[k] >= mag[k + 1] {
                let a = Double(logf(mag[k - 1] + 1e-12)), b = Double(logf(mag[k] + 1e-12)), g = Double(logf(mag[k + 1] + 1e-12))
                let den = a - 2 * b + g
                let delta = den < -1e-9 ? max(-0.5, min(0.5, 0.5 * (a - g) / den)) : 0
                let f = (Double(k) + delta) * binHz
                let pc = (Int((12 * log2(f / 261.6256)).rounded()) % 12 + 12) % 12
                let w = Double(mag[k])
                c[pc] += w; total += w
            }
            if total > 0 {
                for k in 0..<12 { tr += c[k] * fifths[k].0; ti += c[k] * fifths[k].1 }
                tr /= total; ti /= total
                have = true
            }
        }
        if have {
            tre += aTone * (tr - tre); tim += aTone * (ti - tim)
        } else {
            tre *= 1 - aTone; tim *= 1 - aTone          // angle holds, clarity fades
        }
        if tre * tre + tim * tim > 1e-12 {
            var h = Float(atan2(tim, tre) / (2 * .pi))
            if h < 0 { h += 1 }
            hue = h >= 1 ? 0 : h
        }
    }
}

// MARK: - Self-test

/// Assert-based check of the analysis. Returns true when everything holds.
func runSelfTest() -> Bool {
    var ok = true
    func check(_ n: Int, _ name: String, _ pass: Bool, _ detail: String) {
        print("\(pass ? "PASS" : "FAIL") \(n) \(name): \(detail)")
        if !pass { ok = false }
    }
    func fmt(_ x: Float) -> String { String(format: "%.3f", x) }
    func circ(_ a: Float, _ b: Float) -> Float { let d = abs(a - b).truncatingRemainder(dividingBy: 1); return min(d, 1 - d) }
    func dB(_ d: Float) -> Float { powf(10, d / 20) }
    func finite(_ f: Features) -> Bool {
        [f.presence, f.level, f.bass, f.mid, f.treble, f.kick, f.kickHit, f.snap, f.centroid, f.hue, f.clarity, f.order].allSatisfy { $0.isFinite }
    }
    var seed: UInt64 = 12345
    func noise(_ n: Int, rms: Float) -> [Float] {
        (0..<n).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let u: Float = Float(seed >> 40) / 8_388_608 - 1
            return u * rms * Float(3.0).squareRoot()
        }
    }
    func sine(_ n: Int, hz: Double, rate: Double, amp: Float) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * .pi * hz * Double($0) / rate)) }
    }
    /// Pushes in 512-sample blocks, advancing one block of time after each; returns every frame.
    func run(_ a: Analyzer, _ s: [Float], rate: Double) -> [Features] {
        var frames: [Features] = []
        var i = 0
        while i < s.count {
            let n = min(512, s.count - i)
            s[i..<i + n].withUnsafeBufferPointer { a.push($0, sampleRate: rate) }
            frames.append(a.advance(dt: Double(n) / rate))
            i += n
        }
        return frames
    }

    // 1. Silence.
    let f1 = run(Analyzer(), [Float](repeating: 0, count: 144_000), rate: 48_000)
    let l1 = f1.last!
    check(1, "silence", l1.presence < 0.05 && l1.level < 0.05 && !f1.contains { $0.kickHit > 0 },
          "presence=\(fmt(l1.presence)) level=\(fmt(l1.level)) kickHits=\(f1.filter { $0.kickHit > 0 }.count)")

    // 2. A sine at -20 dBFS.
    let a2 = Analyzer()
    let l2 = run(a2, sine(192_000, hz: 440, rate: 48_000, amp: dB(-20)), rate: 48_000).last!
    check(2, "sine -20 dBFS", l2.presence > 0.8 && l2.order > 0.8 && l2.clarity > 0.8 && circ(l2.hue, 0.25) < 0.03,
          "presence=\(fmt(l2.presence)) order=\(fmt(l2.order)) clarity=\(fmt(l2.clarity)) hue=\(fmt(l2.hue))")

    // 3. The same sine, 20 dB quieter, still fills the scale.
    let l3 = run(Analyzer(), sine(192_000, hz: 440, rate: 48_000, amp: dB(-40)), rate: 48_000).last!
    check(3, "sine -40 dBFS", l3.level > 0.3, "level=\(fmt(l3.level))")

    // 4. White noise is disorder.
    let l4 = run(Analyzer(), noise(144_000, rms: dB(-20)), rate: 48_000).last!
    check(4, "white noise", l4.order < 0.25 && l4.clarity < 0.3, "order=\(fmt(l4.order)) clarity=\(fmt(l4.clarity))")

    // 5. The synthetic music, 0 to 28 s (cases 5 and 8).
    let a5 = Analyzer(), synth = Synth()
    var kicks = 0, hueA: [Float] = [], hueB: [Float] = [], peak: Float = 0
    for k in 0..<2625 {
        let block = synth.render(count: 512)
        peak = max(peak, block.map { abs($0) }.max() ?? 0)
        block.withUnsafeBufferPointer { a5.push($0, sampleRate: Synth.sampleRate) }
        let f = a5.advance(dt: 512 / Synth.sampleRate)
        let t = Double(k + 1) * 512 / Synth.sampleRate
        if t >= 14, t < 22, f.kickHit > 0 { kicks += 1 }
        if t >= 8, t < 12 { hueA.append(f.hue) }
        if t >= 26, t < 28 { hueB.append(f.hue) }
    }
    check(5, "kicks 14-22 s", (14...18).contains(kicks) && peak <= 0.5, "kicks=\(kicks) synthPeak=\(fmt(peak))")

    // 6. A change of sample rate keeps the tone.
    let l6 = run(a2, sine(88_200, hz: 440, rate: 44_100, amp: dB(-20)), rate: 44_100).last!
    check(6, "rate change to 44.1 kHz", circ(l6.hue, 0.25) < 0.03, "hue=\(fmt(l6.hue))")

    // 7. A long stall.
    let a7 = Analyzer()
    let big = noise(480_000, rms: dB(-20))
    var i = 0
    while i + 512 <= big.count {
        big[i..<i + 512].withUnsafeBufferPointer { a7.push($0, sampleRate: 48_000) }
        i += 512
    }
    let t0 = ProcessInfo.processInfo.systemUptime
    let f7 = a7.advance(dt: 10)
    let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
    check(7, "10 s stall", finite(f7) && ms < 50, "finite=\(finite(f7)) ms=\(String(format: "%.1f", ms))")

    // 8. The key change moves the hue.
    func circMean(_ h: [Float]) -> Float {
        let c = h.reduce(0) { $0 + cosf(2 * .pi * $1) }, s = h.reduce(0) { $0 + sinf(2 * .pi * $1) }
        var m = atan2f(s, c) / (2 * .pi)
        if m < 0 { m += 1 }
        return m
    }
    let ma = circMean(hueA), mb = circMean(hueB)
    check(8, "key change", circ(ma, mb) > 0.15, "hue 8-12 s=\(fmt(ma)) 26-28 s=\(fmt(mb)) distance=\(fmt(circ(ma, mb)))")

    print(ok ? "selftest: all passed" : "selftest: FAILED")
    return ok
}
