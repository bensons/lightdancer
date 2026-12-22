import Foundation

// Mind mode: the light answers a reasoning model at work instead of music.
// mind-tap.sh sends one small JSON event per line; Mind turns them into the same Features the analyzer makes.
// It sees timing and structure only: when a step lands, what kind it is, how much came back, whether it failed.

/// One line from the tap.
struct MindEvent {
    var ev: String        // "turn", "step", "obs", "tok"
    var kind = ""         // step, tok: think say write run search read other
    var on = false        // turn
    var ok = true         // obs
    var n = 0.0           // step and tok: tokens. obs: size
    var at: Double?       // seconds on Mind's clock; nil counts on arrival

    static let kinds = ["think", "say", "write", "run", "search", "read", "other"]

    init(_ ev: String, kind: String = "", on: Bool = false, ok: Bool = true, n: Double = 0, at: Double? = nil) {
        self.ev = ev; self.kind = kind; self.on = on; self.ok = ok; self.n = n; self.at = at
    }

    /// nil unless the line is a JSON object with a known `ev` and readable fields.
    init?(line: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let ev = o["ev"] as? String else { return nil }
        // A count: finite, not negative, capped so that one absurd line cannot swamp the sums.
        // A field that is missing takes its default. One that is present but unreadable drops the whole line:
        // half of an event is not an event.
        var unreadable = false
        func num(_ key: String) -> Double {
            guard let any = o[key] else { return 0 }
            guard !(any is String), let v = (any as? NSNumber)?.doubleValue, v.isFinite, v >= 0 else { unreadable = true; return 0 }
            return min(v, 1e9)
        }
        self.ev = ev
        switch ev {
        case "turn":
            guard let on = o["on"] as? Bool else { return nil }
            self.on = on
        case "step", "tok":
            guard let kind = o["kind"] as? String, MindEvent.kinds.contains(kind) else { return nil }
            self.kind = kind
            n = num(ev == "tok" ? "n" : "tokens")
        case "obs":
            if let any = o["ok"] {
                guard let ok = any as? Bool else { return nil }
                self.ok = ok
            }
            n = num("size")
        default:
            return nil
        }
        if o["at"] != nil { at = num("at") }
        if unreadable { return nil }
    }
}

/// Turns the tap's events into one Features value per frame.
final class Mind {
    // Calibration knobs, in seconds unless noted. The design's senses table says what each one is for.
    static let presenceRise = 1.5, presenceFall = 6.0
    static let flowTau = 2.0                                 // output tokens drain from the flow bucket
    static let flowFloorGenerating = 0.2, flowFloorWaiting = 0.08   // level while working with nothing landing
    static let flowLevel = 0.8                               // level of the fullest flow; the music score's groove peaks here
    static let intakeTau = 3.0                               // what came back drains from the intake bucket
    static let intakeSwell = 0.55                            // bass of a steady intake; at 1 the body outgrows the screen
    static let gainHalfLife = 8.0, flowGainFloor = 3.0, intakeGainFloor = 4.0   // auto gain; floors in log units
    static let kickStrength: [String: Double] = ["write": 0.9, "run": 0.9, "search": 0.6, "read": 0.5, "other": 0.5]
    static let kickTau = 0.2, kickMerge = 0.12               // calls this close together are one hit
    static let snapTau = 0.1, snapOK = 0.4, snapFailed = 1.0
    static let frictionStep = 0.35, frictionTau = 20.0       // each failed result, and how long it lingers
    static let unresolvedTau = 8.0, orderTau = 0.5      // real sessions: half of all stretches before a commitment last 5.5 s or less
    static let work = ["say", "write", "run", "search", "read"]   // the circle of work, neighbours related
    static let workTau = 6.0, wanderTau = 5.0, toneTau = 2.0   // workTau: how long a kind of work colours what follows
    static let hueOfSay = 0.32, hueHold = 0.05               // amber as built; below this clarity the hue holds
    static let clarityGain = 1.6                             // as the analyzer scales its own tonal vector
    static let shareTau = 10.0                               // memory of visible against reasoning tokens

    private let lock = NSLock()
    private var pending: [MindEvent] = []
    private var lastAt: Double?

    // Render-thread state.
    private var t = 0.0, scheduled: [MindEvent] = []
    private var turnOpen = false, outstanding = 0             // tool calls whose results have not come back
    private var u = 0.0                                       // seconds generating since something was committed
    private var presence = 0.0, order = 1.0, friction = 0.0
    private var flow = 0.0, flowPeak = 0.0, intake = 0.0, intakePeak = 0.0
    private var kick = 0.0, lastHit = -1.0, snap = 0.0
    private var w = [Double](repeating: 0, count: 5), w0 = 0.0   // weight per kind of work; w0 has no direction
    private var tre = 0.0, tim = 0.0, hue = Mind.hueOfSay
    private var visible = 0.0, reasoning = 0.0

    /// Any thread. Parses and queues; drops what it cannot read.
    func push(line: String) {
        if let e = MindEvent(line: line) { push(e) }
    }

    /// Any thread.
    func push(_ e: MindEvent) {
        lock.lock(); defer { lock.unlock() }
        pending.append(e)
        if let at = e.at { lastAt = max(lastAt ?? 0, at) }
    }

    /// The input ended: the turn closes once everything already scheduled has played.
    func close() {
        lock.lock(); defer { lock.unlock() }
        pending.append(MindEvent("turn", on: false, at: lastAt))
    }

    /// Render thread, once per frame.
    func advance(dt: Double) -> Features {
        lock.lock()
        let arrived = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()

        t += dt
        func decay(_ tau: Double) -> Double { exp(-dt / tau) }
        func ease(_ x: inout Double, to target: Double, tau: Double) { x += (target - x) * (1 - exp(-dt / tau)) }

        // Everything fades first, so an event landing in this frame shows at full strength.
        flow *= decay(Mind.flowTau); intake *= decay(Mind.intakeTau)
        kick *= decay(Mind.kickTau); snap *= decay(Mind.snapTau); friction *= decay(Mind.frictionTau)
        let fade = decay(Mind.workTau)
        for k in 0..<5 { w[k] *= fade }
        w0 *= fade
        visible *= decay(Mind.shareTau); reasoning *= decay(Mind.shareTau)

        // Events without a time count now; the rest wait for the clock.
        // ponytail: every scheduled event is looked at each frame; sort once and keep an index if replays grow past ~100k events.
        var due = arrived.filter { $0.at == nil }
        scheduled += arrived.filter { $0.at != nil }
        scheduled.removeAll { e in
            guard e.at! <= t else { return false }
            due.append(e)
            return true
        }
        var hit = 0.0
        for e in due {
            switch e.ev {
            case "turn":
                turnOpen = e.on
                outstanding = 0; u = 0       // a result that never came must not hold the next turn in "waiting"
            case "obs":
                outstanding = max(0, outstanding - 1)
                intake += log(1 + e.n)
                snap = max(snap, e.ok ? Mind.snapOK : Mind.snapFailed)
                if !e.ok { friction = min(1, friction + Mind.frictionStep) }
            default:                         // step, tok
                if e.n > 0 {
                    flow += log(1 + e.n)     // a log, so one 20,000-token thought does not flatten the minute after it
                    if e.kind == "think" { reasoning += e.n } else { visible += e.n }
                }
                // A thought ending commits to nothing, and a tok is only cadence.
                guard e.ev == "step", e.kind != "think" else { break }
                u = 0
                if let k = Mind.work.firstIndex(of: e.kind) { w[k] += 1 }
                if let s = Mind.kickStrength[e.kind] { outstanding += 1; hit = max(hit, s) }
            }
        }

        var f = Features()
        func unit(_ x: Double) -> Float { Float(min(max(x, 0), 1)) }
        if hit > 0 {
            kick = max(kick, hit)
            if t - lastHit >= Mind.kickMerge { f.kickHit = unit(hit); lastHit = t }
        }
        f.kick = unit(kick); f.snap = unit(snap)

        let generating = turnOpen && outstanding == 0
        if generating { u += dt; w0 += dt / Mind.wanderTau }
        ease(&presence, to: turnOpen ? 1 : 0, tau: turnOpen ? Mind.presenceRise : Mind.presenceFall)
        f.presence = unit(presence)

        // Flow and intake, auto-gained like the analyzer's loudness.
        let half = pow(0.5, dt / Mind.gainHalfLife)
        func gain(_ x: Double, _ peak: inout Double, floor: Double) -> Double {
            peak = max(x, peak * half)
            return pow(x / max(peak, floor), 0.6)
        }
        let floor = !turnOpen ? 0 : (generating ? Mind.flowFloorGenerating : Mind.flowFloorWaiting)
        f.level = unit(max(floor, Mind.flowLevel * gain(flow, &flowPeak, floor: Mind.flowGainFloor)))
        f.bass = unit(Mind.intakeSwell * gain(intake, &intakePeak, floor: Mind.intakeGainFloor))

        // Settledness: a behavioural proxy. Failures and time without a commitment both unsettle.
        let unresolved = 1 - exp(-u / Mind.unresolvedTau)
        ease(&order, to: min(max(1 - max(friction, unresolved), 0), 1), tau: Mind.orderTau)
        f.order = unit(order)

        // Kind of work: the analyzer's tonal-vector maths on five kinds in place of twelve pitch classes.
        var x = 0.0, y = 0.0
        for k in 0..<5 {
            let a = 2 * Double.pi * Double(k) / 5
            x += w[k] * cos(a); y += w[k] * sin(a)
        }
        let sum = w0 + w.reduce(0, +)
        ease(&tre, to: sum > 1e-9 ? x / sum : 0, tau: Mind.toneTau)
        ease(&tim, to: sum > 1e-9 ? y / sum : 0, tau: Mind.toneTau)
        let clarity = Mind.clarityGain * (tre * tre + tim * tim).squareRoot()
        if clarity >= Mind.hueHold {
            let h = Mind.hueOfSay + atan2(tim, tre) / (2 * .pi)
            hue = h - h.rounded(.down)
        }
        f.hue = Float(hue) >= 1 ? 0 : Float(hue)
        f.clarity = unit(clarity)

        // Outwardness: the share of recent output that was visible. 0.5 when there is none.
        f.centroid = unit((visible + 0.5) / (visible + reasoning + 1))
        // treble and mid stay 0: nothing is measured for them (subagents would be treble).
        return f
    }

    /// The scripted test thought, on Mind's own clock. Same sections as Synth:
    /// 0-4 waiting | 4-12 one long think | 12-24 a read and search groove | 24-28 write and run
    /// | 28-32 runs that all fail | 32 a word to the person, and the turn closes.
    static func testThought() -> [MindEvent] {
        var e = [MindEvent("turn", on: true, at: 4), MindEvent("step", kind: "think", n: 20_000, at: 12)]
        for i in 0..<12 {
            e.append(MindEvent("step", kind: i % 2 == 0 ? "read" : "search", n: 60, at: 12 + Double(i)))
            e.append(MindEvent("obs", n: 2000, at: 12.5 + Double(i)))
        }
        for i in 0..<4 {
            e.append(MindEvent("step", kind: i % 2 == 0 ? "write" : "run", n: i % 2 == 0 ? 400 : 60, at: 24 + Double(i)))
            e.append(MindEvent("obs", n: 300, at: 24.5 + Double(i)))
        }
        for i in 0..<4 {
            e.append(MindEvent("step", kind: "run", n: 60, at: 28 + Double(i)))
            e.append(MindEvent("obs", ok: false, n: 600, at: 28.5 + Double(i)))
        }
        e.append(MindEvent("step", kind: "say", n: 300, at: 32))
        e.append(MindEvent("turn", on: false, at: 32))
        return e
    }
}

// MARK: - Self-test

/// Assert-based check of Mind. Returns true when everything holds.
func runMindSelfTest() -> Bool {
    var ok = true
    func check(_ n: Int, _ name: String, _ pass: Bool, _ detail: String) {
        print("\(pass ? "PASS" : "FAIL") mind \(n) \(name): \(detail)")
        if !pass { ok = false }
    }
    func fmt(_ x: Float) -> String { String(format: "%.3f", x) }
    func inRange(_ f: Features) -> Bool {
        [f.presence, f.level, f.bass, f.mid, f.treble, f.kick, f.kickHit, f.snap, f.centroid, f.hue, f.clarity, f.order]
            .allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }
    }
    func circ(_ a: Float, _ b: Float) -> Float { let d = abs(a - b).truncatingRemainder(dividingBy: 1); return min(d, 1 - d) }
    func blend(_ f: Features) -> Float { 0.7 * f.order + 0.3 * f.clarity }
    let dt = 1.0 / 60
    /// Steps `m` for `seconds`; element i is the frame that ends (i + 1) / 60 s in.
    func run(_ m: Mind, _ seconds: Double) -> [Features] { (0..<Int((seconds * 60).rounded())).map { _ in m.advance(dt: dt) } }

    // The test thought.
    let m = Mind()
    Mind.testThought().forEach { m.push($0) }
    let fs = run(m, 55)
    func at(_ t: Double) -> Features { fs[Int((t * 60).rounded()) - 1] }

    check(1, "range", fs.allSatisfy(inRange), "every field finite and in 0...1 over 55 s")
    check(2, "presence", at(3.9).presence < 0.01 && at(8).presence > 0.9 && at(55).presence < 0.05 && at(55).level < 0.02,
          "3.9 s=\(fmt(at(3.9).presence)) 8 s=\(fmt(at(8).presence)) 55 s=\(fmt(at(55).presence)) level 55 s=\(fmt(at(55).level))")
    check(3, "settling", blend(at(11.9)) <= 0.35 && blend(at(20)) >= 0.7 && blend(at(31.9)) <= 0.35,
          "blend 11.9 s=\(fmt(blend(at(11.9)))) 20 s=\(fmt(blend(at(20)))) 31.9 s=\(fmt(blend(at(31.9))))")
    let hits = fs.filter { $0.kickHit > 0 }.count
    check(4, "commitment", hits == 20, "kickHit frames=\(hits), calls=20")
    let turn = circ(at(23.9).hue, at(27.9).hue), rise = at(13.1).level - at(12.9).level
    check(5, "kind of work", turn >= 0.08 && rise > 0.1,
          "hue moved \(fmt(turn)) of a turn over 23.9-27.9 s; level rose \(fmt(rise)) across the call at 13 s")

    // A burst: everything that queued while the window was hidden lands in one frame.
    let m6 = Mind()
    m6.push(MindEvent("turn", on: true))
    for _ in 0..<300 { m6.push(MindEvent("step", kind: "run", n: 60)); m6.push(MindEvent("obs", n: 2000)) }
    let f6 = run(m6, 2)
    let hits6 = f6.filter { $0.kickHit > 0 }.count
    check(6, "burst", hits6 == 1 && f6.allSatisfy(inRange), "kickHit frames=\(hits6) in range=\(f6.allSatisfy(inRange))")

    // Lines that are not events.
    let m7 = Mind()
    for line in ["", "nonsense", "{", "[1]", "{}", #"{"ev":"nope"}"#, #"{"ev":"step"}"#, #"{"ev":"turn"}"#,
                 #"{"ev":"obs","size":"big","ok":3}"#, #"{"ev":"obs","ok":"yes"}"#, #"{"ev":"obs","size":-4}"#,
                 #"{"ev":"step","kind":"run","tokens":"many"}"#, #"{"ev":"step","kind":"run","at":"soon"}"#] { m7.push(line: line) }
    let f7 = run(m7, 1)
    let read = MindEvent(line: #"{"ev":"step","kind":"think","tokens":19996,"ms":229932,"at":12.4}"#)
    let still = f7.allSatisfy { $0.presence == 0 && $0.kick == 0 && $0.snap == 0 && $0.bass == 0 && $0.kickHit == 0 }
    check(7, "garbage", f7.allSatisfy(inRange) && still && read?.kind == "think" && read?.n == 19996 && read?.at == 12.4,
          "in range=\(f7.allSatisfy(inRange)) the light unchanged=\(still) a good line reads=\(read != nil)")

    // A tool call whose result never comes must not hold the next turn in "waiting on a tool".
    let m8 = Mind()
    m8.push(MindEvent("turn", on: true))
    m8.push(MindEvent("step", kind: "run"))
    let waiting = run(m8, 3).last!.level
    m8.push(MindEvent("turn", on: true))
    let generating = run(m8, 3).last!.level
    check(8, "lost result", waiting < 0.1 && generating >= 0.19, "level waiting=\(fmt(waiting)) after the next prompt=\(fmt(generating))")

    // A stall, and the end of the input.
    let m9 = Mind()
    m9.push(MindEvent("turn", on: true, at: 1))
    m9.push(MindEvent("step", kind: "say", n: 300, at: 5))
    m9.close()
    let f9 = run(m9, 30)
    check(9, "end of input", f9[Int(4.9 * 60) - 1].presence > 0.5 && f9.last!.presence < 0.05,
          "presence 4.9 s=\(fmt(f9[Int(4.9 * 60) - 1].presence)) 30 s=\(fmt(f9.last!.presence))")

    // The world answers: a result is the snare, feeds the body, and hands the turn back to the model.
    let m10 = Mind()
    m10.push(MindEvent("turn", on: true))
    m10.push(MindEvent("step", kind: "run"))
    _ = run(m10, 0.5)
    m10.push(MindEvent("obs", n: 2000))
    let answered = m10.advance(dt: dt)
    let later = run(m10, 20).last!                       // generating again, and nothing committed for 20 s
    m10.push(MindEvent("step", kind: "run"))
    m10.push(MindEvent("obs", ok: false, n: 10))
    let failed = m10.advance(dt: dt)
    check(10, "answer", abs(answered.snap - 0.4) < 0.001 && answered.bass > 0.3 && later.order < 0.2 && abs(failed.snap - 1) < 0.001,
          "snap ok=\(fmt(answered.snap)) failed=\(fmt(failed.snap)) bass=\(fmt(answered.bass)) order 20 s after the result=\(fmt(later.order))")

    // Colour: each kind of work has its place on the circle; a long thought pales it; words face outward.
    let said = Mind(), ran = Mind()
    said.push(MindEvent("turn", on: true)); ran.push(MindEvent("turn", on: true))
    var fSaid = Features(), fRan = Features()
    for _ in 0..<4 {
        said.push(MindEvent("step", kind: "say", n: 300))
        ran.push(MindEvent("step", kind: "run", n: 60)); ran.push(MindEvent("obs", n: 100))
        fSaid = run(said, 1).last!; fRan = run(ran, 1).last!
    }
    ran.push(MindEvent("step", kind: "think", n: 20_000))
    let thought = run(ran, 30).last!
    check(11, "colour", circ(fSaid.hue, 0.32) < 0.02 && circ(fRan.hue, 0.72) < 0.02 && fSaid.clarity > 0.8 && thought.clarity < 0.3
          && fSaid.centroid > 0.8 && thought.centroid < 0.2,
          "hue say=\(fmt(fSaid.hue)) run=\(fmt(fRan.hue)) clarity say=\(fmt(fSaid.clarity)) after a 30 s thought=\(fmt(thought.clarity)) "
          + "centroid say=\(fmt(fSaid.centroid)) thought=\(fmt(thought.centroid))")

    // Calls 0.05 s apart are one hit, 0.2 s apart are two. A thought ending commits to nothing.
    // A stall in the middle of work leaves every field in range.
    let m12 = Mind()
    m12.push(MindEvent("turn", on: true))
    var f12: [Features] = []
    for gap in [0.05, 0.2, 10.0] {
        m12.push(MindEvent("step", kind: "read", n: 60)); m12.push(MindEvent("obs", n: 100))
        f12 += run(m12, gap)
    }
    let unsettled = f12.last!.order                      // 10 s of generating since the last result
    m12.push(MindEvent("step", kind: "think", n: 5000))
    let afterThought = run(m12, 1).last!.order
    let stalls = [m12.advance(dt: 10), m12.advance(dt: 0), m.advance(dt: 10)]
    let hits12 = f12.filter { $0.kickHit > 0 }.count
    check(12, "merge, thought, stall", hits12 == 2 && unsettled < 0.4 && afterThought < 0.4 && stalls.allSatisfy(inRange),
          "kickHit frames=\(hits12) of 3 calls; order before the thought=\(fmt(unsettled)) after=\(fmt(afterThought)) stalls in range=\(stalls.allSatisfy(inRange))")

    print(ok ? "mind selftest: all passed" : "mind selftest: FAILED")
    return ok
}
