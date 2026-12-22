import Foundation

// Top mode: the light answers this Mac at work, from the figures the Unix command `top` shows.
// MachineReader asks the kernel what happened since it last asked; Top turns those readings into the same
// Features the analyzer makes. It sees numbers only: how busy the cores are, how much came and went, how many
// processes began and ended. A program is a place on the colour circle: a Vitals has no field that could
// hold its name.

/// What the machine did over one stretch of time.
struct Vitals {
    var dt = MachineReader.interval   // seconds this covers
    var busy = 0.0                    // share of all cores at work, 0...1, Lightdancer's own work left out
    var kernel = 0.0                  // share of that work done inside the kernel, 0...1
    var born = 0, died = 0            // processes that began and ended
    var bytesIn = 0.0                 // taken in: from the network, and read from disk into memory
    var bytesOut = 0.0                // sent to the network
    var squeezed = 0.0                // pages compressed or swapped out because memory ran short
    var work: [(angle: Double, share: Double)] = []   // programs seen working: place on the colour circle
                                                      // (radians), and CPU used in seconds of the whole machine
    var at: Double?                   // seconds on Top's clock; nil counts on arrival
}

/// Turns the machine's readings into one Features value per frame.
final class Top {
    // Calibration knobs, in seconds unless noted.
    static let presenceRise = 1.5, presenceFall = 6.0
    static let idleCores = 0.1, awakeCores = 0.4             // cores at work: the ember at or below idle, fully there from awake
    static let loadTau = 0.25                                // readings come 20 times a second, frames faster
    static let fullLevel = 0.8, levelCurve = 0.4             // level with every core at work, where the music score's groove
                                                             // peaks; the curve lets one busy core show among many
    static let usualTau = 3.0                                // how long work goes on before it is what the machine is "just doing"
    static let surgeLevel = 0.25, surgeFloorCores = 0.25     // level added per doubling above that; stirrings smaller than the floor do not flare
    static let rateUnit = 16_384.0, rateFull = 67_108_864.0  // bytes per second: where traffic starts to show, where it tops out
    static let rateTau = 0.5
    static let intakeSwell = 0.7                             // bass of the fullest intake; at 1 the body outgrows the screen
    static let kickOne = 0.5, kickDoubling = 0.1, kickMost = 0.9   // one process starting, and each doubling of how many started together
    static let kickTau = 0.2, kickMerge = 0.2                // starts this close together are one hit: five a second at most
    static let snapOne = 0.4, snapDoubling = 0.1, snapTau = 0.1
    static let strainFrom = 0.35, strainFull = 0.95          // share of all cores: where the body starts to unsettle, where it is all turbulence
    static let squeezeStep = 0.35, squeezePages = 10_000.0   // friction from that many pages squeezed
    static let frictionTau = 20.0, orderTau = 0.5
    static let workTau = 3.0, toneTau = 1.0                  // workTau: how long a program's work colours what follows
    static let hueHold = 0.05                                // as Mind: below this clarity the hue holds
    static let clarityGain = 2.5                             // among dozens of programs, one doing two fifths of the work is a clear key
    static let outwardTau = 2.0
    static let backlog = 1200                                // readings kept while no frame asks for them: a minute

    private let cores: Double
    private let lock = NSLock()
    private var pending: [Vitals] = []

    // Render-thread state.
    private var t = 0.0, scheduled: [Vitals] = []
    private var busy = 0.0, outward = 0.5, rateIn = 0.0, rateOut = 0.0   // the latest reading, which the senses ease towards
    private var load = 0.0, usual: Double?, presence = 0.0, order = 1.0, friction = 0.0
    private var intake = 0.0, outflow = 0.0, centroid = 0.5
    private var kick = 0.0, lastHit = -1.0, snap = 0.0
    private var wx = 0.0, wy = 0.0, wsum = 0.0               // recent work as a vector on the colour circle, and all recent work
    private var tre = 0.0, tim = 0.0, hue = 0.0

    /// `cores`: how many this machine has. What counts as idle, and as a lot, is measured in cores at work.
    init(cores: Int = ProcessInfo.processInfo.activeProcessorCount) { self.cores = Double(max(cores, 1)) }

    /// A Top with the scripted test load already scheduled on its clock: the same on every machine.
    static func scripted() -> Top {
        let top = Top(cores: 8)
        testLoad().forEach { top.push($0) }
        return top
    }

    /// Any thread.
    func push(_ v: Vitals) {
        lock.lock(); defer { lock.unlock() }
        pending.append(v)
        // A hidden window draws no frames. Live readings must not pile up behind it; a script is never cut.
        if v.at == nil, pending.count > Top.backlog { pending.removeFirst(pending.count - Top.backlog) }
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
        func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(max((x - a) / (b - a), 0), 1) }

        // Everything fades first, so a reading landing in this frame shows at full strength.
        kick *= decay(Top.kickTau); snap *= decay(Top.snapTau); friction *= decay(Top.frictionTau)
        let fade = decay(Top.workTau)
        wx *= fade; wy *= fade; wsum *= fade

        // Readings without a time count now; the rest wait for the clock.
        var due = arrived.filter { $0.at == nil }
        scheduled += arrived.filter { $0.at != nil }
        scheduled.removeAll { v in
            guard v.at! <= t else { return false }
            due.append(v)
            return true
        }
        var hit = 0.0
        for v in due {
            busy = v.busy
            outward = v.busy > 0 ? 1 - v.kernel : 0.5        // with nothing running it faces neither way
            rateIn = v.bytesIn / max(v.dt, 1e-3); rateOut = v.bytesOut / max(v.dt, 1e-3)
            if v.born > 0 { hit = max(hit, min(Top.kickMost, Top.kickOne + Top.kickDoubling * log2(Double(v.born)))) }
            if v.died > 0 { snap = max(snap, min(1, Top.snapOne + Top.snapDoubling * log2(Double(v.died)))) }
            friction = min(1, friction + Top.squeezeStep * v.squeezed / Top.squeezePages)
            wsum += v.busy * v.dt
            for w in v.work { wx += w.share * cos(w.angle); wy += w.share * sin(w.angle) }
        }

        var f = Features()
        func unit(_ x: Double) -> Float { Float(min(max(x, 0), 1)) }
        if hit > 0 {
            kick = max(kick, hit)
            if t - lastHit >= Top.kickMerge { f.kickHit = unit(hit); lastHit = t }
        }
        f.kick = unit(kick); f.snap = unit(snap)

        // How hard it is working: a steady glow for steady work, and a flare when it picks up. The flare is
        // measured against what it has just been doing, which starts as whatever it was doing on entry.
        ease(&load, to: busy, tau: Top.loadTau)
        var settled = usual ?? busy
        ease(&settled, to: load, tau: Top.usualTau)
        if !due.isEmpty || usual != nil { usual = settled }
        let stir = Top.surgeFloorCores / cores
        let surge = max(0, log2((load + stir) / (settled + stir)))
        f.level = unit(Top.fullLevel * pow(load, Top.levelCurve) + Top.surgeLevel * surge)
        let waking = ramp(load * cores, Top.idleCores, Top.awakeCores)
        ease(&presence, to: waking, tau: waking > presence ? Top.presenceRise : Top.presenceFall)
        f.presence = unit(presence)

        // What comes in swells the body; what goes out is the sparkle. A log scale: traffic spans five decades.
        func loudness(_ rate: Double) -> Double { log2(1 + rate / Top.rateUnit) / log2(1 + Top.rateFull / Top.rateUnit) }
        ease(&intake, to: loudness(rateIn), tau: Top.rateTau)
        ease(&outflow, to: loudness(rateOut), tau: Top.rateTau)
        f.bass = unit(Top.intakeSwell * intake)
        f.treble = unit(outflow)

        // Settledness: cores near flat out and memory running short both unsettle.
        ease(&order, to: 1 - max(friction, ramp(load, Top.strainFrom, Top.strainFull)), tau: Top.orderTau)
        f.order = unit(order)

        // Whose work it is: Mind's tonal-vector maths, with a place on the circle for every program.
        // Work the reader could not put a program to (other users', the kernel's) has no direction, and pales it.
        ease(&tre, to: wsum > 1e-9 ? wx / wsum : 0, tau: Top.toneTau)
        ease(&tim, to: wsum > 1e-9 ? wy / wsum : 0, tau: Top.toneTau)
        let clarity = Top.clarityGain * (tre * tre + tim * tim).squareRoot()
        if clarity >= Top.hueHold {
            let h = atan2(tim, tre) / (2 * .pi)
            hue = h - h.rounded(.down)
        }
        f.hue = Float(hue) >= 1 ? 0 : Float(hue)
        f.clarity = unit(clarity)

        // Outwardness: the share of the work done by programs themselves, against the kernel on their behalf.
        ease(&centroid, to: outward, tau: Top.outwardTau)
        f.centroid = unit(centroid)
        // mid stays 0: nothing is measured for it.
        return f
    }

    /// The scripted test load, on Top's own clock, one reading every 0.05 s, for a machine of 8 cores. Same
    /// sections as Synth: 0-4 idle | 4-12 one program computing | 12-24 a groove: a process starts every half second and ends
    /// a quarter second later, with data coming in | 24-28 another program takes over, sending data out
    /// | 28-32 every core flat out on many programs, memory short | 32-36 idle.
    static func testLoad() -> [Vitals] {
        let dt = MachineReader.interval, first = 1.0, second = first + 0.4 * 2 * Double.pi
        return (0..<720).map { i in
            let t = Double(i) * dt
            var v = Vitals(dt: dt, at: t)
            switch t {
            case 4..<12:
                v.busy = 0.1; v.kernel = 0.1
                v.work = [(first, v.busy * dt)]
            case 12..<24:
                v.busy = 0.3; v.kernel = 0.2
                v.work = [(first, v.busy * dt)]
                v.born = i % 10 == 0 ? 1 : 0; v.died = i % 10 == 5 ? 1 : 0
                v.bytesIn = 2_000_000 * dt
            case 24..<28:
                v.busy = 0.3; v.kernel = 0.2
                v.work = [(second, v.busy * dt)]
                v.bytesOut = 1_000_000 * dt
            case 28..<32:
                v.busy = 1; v.kernel = 0.6
                v.work = (0..<8).map { (2 * Double.pi * Double($0) / 8, v.busy * dt / 8) }
                v.squeezed = 2000
            default: break
            }
            return v
        }
    }
}

// MARK: - Reading the machine

/// Asks the kernel for the figures `top` shows, and reports what changed since it last asked.
/// Whole-machine figures need no privilege. A process's own figures can be read only for this user's
/// processes: work by the rest counts as busy, but has no program to its name.
struct MachineReader {
    static let interval = 0.05    // seconds between readings
    static let scanEvery = 10     // readings between slow looks, at each process and at paging: listing processes is
                                  // cheap and asking each one is not, and the kernel answers the paging call only a
                                  // few times a second, repeating its last answer to anyone who asks more often
    static let worthNaming = 1e6  // nanoseconds of CPU since the last look for a program to count as working

    private let host = mach_host_self(), me = getpid()
    private let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
    private var timebase = mach_timebase_info_data_t()
    private var then: UInt64?                               // nil until the first reading
    private var ticks = [UInt32](repeating: 0, count: 4)    // user, system, idle, nice: hundredths of a second, all cores
    private var mine = 0.0                                  // CPU seconds this process has used
    private var pagedIn: UInt64 = 0, squeezed: UInt64 = 0, netIn: UInt64 = 0, netOut: UInt64 = 0
    private var paging = 0.0                                // bytes a second read from disk into memory, as of the last slow look
    private var alive = Set<pid_t>()
    private var spent: [pid_t: UInt64] = [:], scanned: UInt64?, untilScan = 0   // CPU nanoseconds per process at the last look

    init() { mach_timebase_info(&timebase) }

    /// What happened since the last call. The first call only takes the starting figures, and returns nil.
    mutating func read() -> Vitals? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        defer { then = now }

        // Asked core by core: the one call for the whole machine (host_statistics) is among those the kernel
        // answers only a few times a second.
        var ticksNow = [UInt32](repeating: 0, count: 4)
        var processors: natural_t = 0, info: processor_info_array_t?, count: mach_msg_type_number_t = 0
        if host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processors, &info, &count) == KERN_SUCCESS, let info {
            for i in 0..<Int(count) { ticksNow[i % 4] &+= UInt32(bitPattern: info[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(count) * MemoryLayout<integer_t>.size))
        } else {
            ticksNow = ticks                                               // no answer: nothing is known to have happened
        }
        let spentTicks = zip(ticks, ticksNow).map { Double($1 &- $0) }     // the counters wrap after some weeks awake
        ticks = ticksNow

        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let mineNow = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let mineSpent = mineNow - mine
        mine = mineNow

        /// A counter's rise since `last`, which it then replaces. A counter that fell (it wrapped, or a
        /// network interface went away) counts as no change.
        func rise(_ current: UInt64, since last: inout UInt64) -> Double {
            defer { last = current }
            return current >= last ? Double(current - last) : 0
        }

        var received: UInt64 = 0, sent: UInt64 = 0
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&interfaces) == 0 {
            var next = interfaces
            while let entry = next {
                if entry.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = entry.pointee.ifa_data {
                    let totals = data.assumingMemoryBound(to: if_data.self).pointee
                    received += UInt64(totals.ifi_ibytes); sent += UInt64(totals.ifi_obytes)
                }
                next = entry.pointee.ifa_next
            }
            freeifaddrs(interfaces)
        }
        let bytesIn = rise(received, since: &netIn), bytesOut = rise(sent, since: &netOut)

        var list = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let listed = Int(proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size)))
        list = list.prefix(max(listed, 0)).filter { $0 > 0 }
        let aliveNow = Set(list)
        let born = aliveNow.subtracting(alive).count, died = alive.subtracting(aliveNow).count
        alive = aliveNow

        // The slow look.
        var work: [(angle: Double, share: Double)] = [], pagesSqueezed = 0.0
        untilScan -= 1
        if untilScan <= 0 {
            untilScan = MachineReader.scanEvery
            var vm = vm_statistics64_data_t()
            count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
            let answered = withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
            } == KERN_SUCCESS
            if answered {
                let pagesIn = rise(vm.pageins, since: &pagedIn)
                pagesSqueezed = rise(vm.compressions &+ vm.swapouts, since: &squeezed)
                // Spread over the readings until the next look, so the body swells instead of jumping.
                paging = scanned.map { pagesIn * Double(getpagesize()) / max(Double(now - $0) / 1e9, 1e-3) } ?? 0
            }
            work = scan(list, now: now)
        }

        guard let then else { return nil }
        var v = Vitals(dt: Double(now - then) / 1e9)
        let working = spentTicks[0] + spentTicks[1] + spentTicks[3], all = working + spentTicks[2]
        if all > 0 { v.busy = min(max(working - 100 * mineSpent, 0) / all, 1) }
        if working > 0 { v.kernel = spentTicks[1] / working }
        v.born = born; v.died = died
        v.bytesIn = bytesIn + paging * v.dt; v.bytesOut = bytesOut
        v.squeezed = pagesSqueezed
        v.work = work
        return v
    }

    /// The CPU each readable process has used since the last look, by program. The first look only
    /// takes the starting figures.
    private mutating func scan(_ list: [pid_t], now: UInt64) -> [(angle: Double, share: Double)] {
        let span = scanned.map { Double(now - $0) * cores }      // CPU nanoseconds the machine had to give
        scanned = now
        var seen: [pid_t: UInt64] = [:], work: [(angle: Double, share: Double)] = []
        seen.reserveCapacity(list.count)
        var name = [CChar](repeating: 0, count: 64)
        for pid in list where pid != me {
            var info = proc_taskinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size)) > 0 else { continue }
            let used = (info.pti_total_user &+ info.pti_total_system) &* UInt64(timebase.numer) / UInt64(timebase.denom)
            seen[pid] = used
            guard let span else { continue }
            // Not seen at the last look: it began since, so all it has used counts. Less than before: the
            // number was handed to a new process, and the same holds.
            let before = spent[pid] ?? 0
            let since = min(Double(used >= before ? used - before : used), span)
            guard since >= MachineReader.worthNaming, proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
            work.append((MachineReader.angle(of: name), since / 1e9 / cores))
        }
        spent = seen
        return work
    }

    /// A program's place on the colour circle, in radians: the same for every process of the program, on
    /// every run. Only the name's first word counts, so an app's helpers share its colour.
    static func angle(of name: [CChar]) -> Double {
        var h: UInt32 = 2_166_136_261                            // FNV-1a: Swift's own hashing differs from run to run
        for c in name {
            if c == 0 || c == 32 { break }
            h = (h ^ UInt32(UInt8(bitPattern: c))) &* 16_777_619
        }
        return 2 * Double.pi * Double(h) / 4_294_967_296
    }
}

/// Reads the machine on its own thread until stopped.
final class MachineWatch {
    private let thread: Thread

    /// `emit` is called on the watch's thread.
    init(emit: @escaping (Vitals) -> Void) {
        thread = Thread {
            var reader = MachineReader()
            while !Thread.current.isCancelled {
                if let v = reader.read() { emit(v) }
                Thread.sleep(forTimeInterval: MachineReader.interval)
            }
        }
        thread.start()
    }

    func stop() { thread.cancel() }
    deinit { thread.cancel() }
}

// MARK: - Self-test

/// Assert-based check of Top and of the reader. Returns true when everything holds.
func runTopSelfTest() -> Bool {
    var ok = true
    func check(_ n: Int, _ name: String, _ pass: Bool, _ detail: String) {
        print("\(pass ? "PASS" : "FAIL") top \(n) \(name): \(detail)")
        if !pass { ok = false }
    }
    func fmt(_ x: Float) -> String { String(format: "%.3f", x) }
    func inRange(_ f: Features) -> Bool {
        [f.presence, f.level, f.bass, f.mid, f.treble, f.kick, f.kickHit, f.snap, f.centroid, f.hue, f.clarity, f.order]
            .allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }
    }
    func circ(_ a: Float, _ b: Float) -> Float { let d = abs(a - b).truncatingRemainder(dividingBy: 1); return min(d, 1 - d) }
    let dt = 1.0 / 60
    /// Steps `top` for `seconds`; element i is the frame that ends (i + 1) / 60 s in.
    func run(_ top: Top, _ seconds: Double) -> [Features] { (0..<Int((seconds * 60).rounded())).map { _ in top.advance(dt: dt) } }
    /// A machine that has been doing `v` for `seconds`.
    func steady(_ v: Vitals, _ seconds: Double = 20, on top: Top = Top(cores: 18)) -> Features {
        var last = Features()
        for _ in 0..<Int(seconds / v.dt) { top.push(v); last = run(top, v.dt).last! }
        return last
    }

    // The test load.
    let top = Top.scripted()
    let fs = run(top, 55)
    func at(_ t: Double) -> Features { fs[Int((t * 60).rounded()) - 1] }

    check(1, "range", fs.allSatisfy(inRange), "every field finite and in 0...1 over 55 s")
    check(2, "waking", at(3.9).presence < 0.01 && at(8).presence > 0.9 && at(55).presence < 0.05 && at(55).level < 0.02
          && at(11.9).level > 0.3 && at(23.9).level > at(11.9).level + 0.1 && at(12.5).level > at(23.9).level + 0.15,
          "presence 3.9 s=\(fmt(at(3.9).presence)) 8 s=\(fmt(at(8).presence)) 55 s=\(fmt(at(55).presence)); "
          + "level 0.8 cores=\(fmt(at(11.9).level)) 2.4 cores=\(fmt(at(23.9).level)) as it picks up=\(fmt(at(12.5).level)) 55 s=\(fmt(at(55).level))")
    let hits = fs.filter { $0.kickHit > 0 }.count
    let snare = fs[Int(12.2 * 60)..<Int(12.3 * 60)].map { $0.snap }.max()!, quiet = at(12.2).snap   // the first ends at 12.25 s
    check(3, "beat", hits == 24 && abs(snare - 0.4) < 0.01 && quiet < 0.01,
          "kickHit frames=\(hits), processes started=24; snap as one ends=\(fmt(snare)) just before=\(fmt(quiet))")
    let turn = circ(at(23.9).hue, at(27.9).hue)
    check(4, "whose work", turn >= 0.2 && at(20).clarity > 0.8 && at(31.9).clarity < 0.3,
          "hue moved \(fmt(turn)) of a turn from one program to the next; clarity one program=\(fmt(at(20).clarity)) many=\(fmt(at(31.9).clarity))")
    check(5, "strain", at(20).order >= 0.9 && at(31.9).order <= 0.1 && at(50).order >= 0.5,
          "order at ease=\(fmt(at(20).order)) flat out and short of memory=\(fmt(at(31.9).order)) 18 s after=\(fmt(at(50).order))")
    check(6, "traffic", at(20).bass > 0.3 && at(20).treble < 0.01 && at(27.9).treble > 0.3 && at(27.9).bass < 0.01,
          "bass with data coming in=\(fmt(at(20).bass)) treble=\(fmt(at(20).treble)); going out bass=\(fmt(at(27.9).bass)) treble=\(fmt(at(27.9).treble))")

    // How hard: one core in eighteen shows, more work is more level, picking up flares and easing off does
    // not, a machine entered while busy does not flare, and an idle machine rests.
    let one = steady(Vitals(busy: 1.0 / 18)), half = steady(Vitals(busy: 0.5)), resting = steady(Vitals(busy: 0.005))
    let spell = Top(cores: 18)
    _ = steady(Vitals(busy: 1.0 / 18), on: spell)
    let flare = steady(Vitals(busy: 0.5), 1, on: spell)
    _ = steady(Vitals(busy: 0.5), on: spell)
    let eased = steady(Vitals(busy: 1.0 / 18), 1, on: spell)
    let entered = steady(Vitals(busy: 0.5), 1)
    check(7, "how hard", one.level > 0.2 && half.level > one.level + 0.2 && flare.level > half.level + 0.15 && eased.level < one.level + 0.02
          && entered.level < half.level + 0.02 && one.presence > 0.95 && resting.presence < 0.01,
          "level one core of 18=\(fmt(one.level)) half the cores=\(fmt(half.level)) 1 s after picking up to half=\(fmt(flare.level)) "
          + "1 s after easing off=\(fmt(eased.level)) 1 s after entering at half=\(fmt(entered.level)); presence idle=\(fmt(resting.presence))")

    // Colour: a program keeps its place on the circle, work nobody can be named for pales it, and the
    // kernel's share darkens it.
    let place = 2.0, share = 0.2 * MachineReader.interval
    let named = steady(Vitals(busy: 0.2, kernel: 0.1, work: [(place, share)]))
    let unnamed = steady(Vitals(busy: 0.2, kernel: 0.9, work: [(place, share / 12)]))
    check(8, "colour", circ(named.hue, Float(place / (2 * .pi))) < 0.01 && named.clarity > 0.9 && unnamed.clarity < 0.3
          && named.centroid > 0.85 && unnamed.centroid < 0.15,
          "hue=\(fmt(named.hue)) for a program at \(fmt(Float(place / (2 * .pi)))); clarity named=\(fmt(named.clarity)) "
          + "mostly unnamed=\(fmt(unnamed.clarity)); centroid own work=\(fmt(named.centroid)) kernel's=\(fmt(unnamed.centroid))")

    // A burst: everything read while the window was hidden lands in one frame. Starts 0.1 s apart are one
    // hit, 0.3 s apart are two. A stall leaves every field in range.
    let hidden = Top(cores: 18)
    for _ in 0..<5000 { hidden.push(Vitals(busy: 0.5, born: 3, died: 3, bytesIn: 1e6, squeezed: 500, work: [(1, 0.025)])) }
    let burst = run(hidden, 2)
    let burstHits = burst.filter { $0.kickHit > 0 }.count
    let pair = Top(cores: 18)
    var paired: [Features] = []
    for gap in [0.1, 0.3, 1.0] { pair.push(Vitals(born: 1)); paired += run(pair, gap) }
    let pairHits = paired.filter { $0.kickHit > 0 }.count
    let stalls = [hidden.advance(dt: 10), hidden.advance(dt: 0), top.advance(dt: 10)]
    check(9, "burst, merge, stall", burstHits == 1 && burst.allSatisfy(inRange) && pairHits == 2 && stalls.allSatisfy(inRange),
          "kickHit frames=\(burstHits) for 5000 readings in one frame, \(pairHits) of 3 starts; in range=\(burst.allSatisfy(inRange)) "
          + "stalls in range=\(stalls.allSatisfy(inRange))")

    // The reader, on this machine: figures that make sense, a process seen to begin and end, and a core
    // kept busy seen as busy in every reading (a figure asked for too often comes back unchanged, as none).
    var reader = MachineReader()
    let starting = reader.read()
    let child = Process(), burner = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["0.3"]
    burner.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
    burner.standardOutput = FileHandle.nullDevice
    let ran = (try? child.run()) != nil && (try? burner.run()) != nil
    var readings: [Vitals] = []
    for _ in 0..<24 {
        Thread.sleep(forTimeInterval: MachineReader.interval)
        if let v = reader.read() { readings.append(v) }
    }
    if burner.isRunning { burner.terminate() }
    let coreShare = 1 / Double(ProcessInfo.processInfo.activeProcessorCount)
    let seenBusy = readings.dropFirst(2).filter { $0.busy >= 0.5 * coreShare }.count      // two readings for it to get going
    let sane = readings.allSatisfy { v in
        (0...1).contains(v.busy) && (0...1).contains(v.kernel) && v.dt > 0.02 && v.dt < 1
            && v.bytesIn >= 0 && v.bytesOut >= 0 && v.squeezed >= 0
            && v.work.allSatisfy { (0..<2 * Double.pi).contains($0.angle) && $0.share > 0 && $0.share <= v.dt * Double(MachineReader.scanEvery) * 2 }
    }
    let born = readings.reduce(0) { $0 + $1.born }, died = readings.reduce(0) { $0 + $1.died }
    let programs = readings.map { $0.work.count }.max() ?? 0
    let busiest = readings.map { $0.busy }.max() ?? 0
    check(10, "reader", starting == nil && readings.count == 24 && sane && ran && born >= 2 && died >= 1 && born < 500
          && seenBusy == 22 && programs >= 1,
          "first reading nil=\(starting == nil), \(readings.count) more, sane=\(sane); children ran=\(ran), processes born=\(born) died=\(died); "
          + "a busy core seen in \(seenBusy) of 22 readings, busiest=\(fmt(Float(busiest))) of all cores, programs seen working=\(programs)")
    let clang = "clang".utf8CString.map { $0 }, helper = "clang helper".utf8CString.map { $0 }, swift = "swiftc".utf8CString.map { $0 }
    let same = MachineReader.angle(of: clang) == MachineReader.angle(of: helper), other = MachineReader.angle(of: clang) != MachineReader.angle(of: swift)
    check(11, "a program's place", same && other && abs(MachineReader.angle(of: clang) - 2 * .pi * 0.7782) < 0.001,
          "clang=\(fmt(Float(MachineReader.angle(of: clang) / (2 * .pi)))) of a turn; its helper shares it=\(same), swiftc differs=\(other)")

    print(ok ? "top selftest: all passed" : "top selftest: FAILED")
    return ok
}
