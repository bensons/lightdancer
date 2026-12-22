import Foundation

// Lightdancer: answers in light. What it answers is the mode.
//
//   --mode NAME       music (default): whatever this Mac is playing
//                     mind: a Claude Code session at work, read from its transcript on this Mac
//                     test: built-in test music (silent, needs no permission)
//                     The number keys switch while it runs: 1 music, 2 mind, 3 test.
//   --session FILE    mind: the session file to follow (default: the most recently active one; 2 picks again)
//   --replay FILE     mind: perform a finished session instead; waits over 20 s are shortened
//   --dance NAME      the look: threads (default) or film; Space switches while it runs
//   --windowed        start in a window instead of fullscreen
//   --display N       which screen to perform on (0 = main)
//   --probe           check that system audio can be captured, report, and quit
//   --tap-with-output fallback capture layout, if --probe reports no callbacks (read in SystemAudioTap)
//   --selftest        run the self-checks (audio analysis, mind, the session reader), exit 0 or 1
//   --check FILE      compare what the session reader makes of a session file with counts from its records
//   --snapshot DIR    render stills offline as PNGs   [--scripted] [--mode NAME] [--replay FILE] [--dance NAME]
//                     [--size WxH] [--at s,s,...]; mind without --replay renders the scripted test thought
//   --mind, --synthetic   older spellings of --mode mind and --mode test
//
// Unknown arguments are ignored: macOS adds its own when it launches an app.

setlinebuf(stdout)   // so output survives being redirected to a file and then killed

var args = Array(CommandLine.arguments.dropFirst())

func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

/// Test music -> analyzer -> features, paced by the frames that ask for it. Starts from the top each time.
func synthSource() -> (Double) -> Features {
    let synth = Synth(), analyzer = Analyzer()
    var owed = 0.0
    return { dt in
        owed += dt * Synth.sampleRate
        let n = Int(owed)
        owed -= Double(n)
        synth.render(count: n).withUnsafeBufferPointer { analyzer.push($0, sampleRate: Synth.sampleRate) }
        return analyzer.advance(dt: dt)
    }
}

/// The hand-written score in Features.swift: judges the renderer without any audio analysis.
func scriptedSource() -> (Double) -> Features {
    var t = 0.0
    return { dt in
        t += dt
        return Features.scripted(at: t)
    }
}

/// Mind with everything it will see already scheduled on its own clock: a finished session, or with no
/// path the scripted test thought in Mind.swift. nil if the session file cannot be read.
func thoughtSource(replaying path: String?) -> ((Double) -> Features)? {
    let mind = Mind()
    if let path {
        guard let events = replayEvents(path: path) else { return nil }
        events.forEach { mind.push($0) }
        mind.close()
    } else {
        Mind.testThought().forEach { mind.push($0) }
    }
    return { dt in mind.advance(dt: dt) }
}

var mode = Mode.music
if let name = value("--mode") {
    if let named = Mode.allCases.first(where: { $0.name == name }) { mode = named }
    else { fputs("lightdancer: no mode called \(name); performing music\n", stderr) }
}
if flag("--mind") { mode = .mind }
if flag("--synthetic") { mode = .test }
let session = value("--session"), replay = value("--replay")
if session != nil || replay != nil { mode = .mind }      // they only mean something there

let dance = value("--dance") ?? "threads"
if dance != "threads" && dance != "film" { fputs("lightdancer: no dance called \(dance); dancing threads\n", stderr) }
let film = dance == "film"

if flag("--selftest") {
    let audio = runSelfTest(), mind = runMindSelfTest(), reader = runTranscriptSelfTest()   // run all, whatever the first says
    let keys = Mode.allCases.map { "\($0.rawValue) \($0.name)" }
    let modes = keys == ["1 music", "2 mind", "3 test"]                                     // what the README promises
    print("\(modes ? "PASS" : "FAIL") modes: keys and names are \(keys.joined(separator: ", "))")
    exit(audio && mind && reader && modes ? 0 : 1)
}
if flag("--probe") { runProbe() }
if let path = value("--check") { exit(runSessionCheck(path: path) ? 0 : 1) }

if let dir = value("--snapshot") {
    let size = (value("--size") ?? "1280x720").split(separator: "x").compactMap { Int($0) }
    let times = (value("--at") ?? "2,9,16,16.1,16.4,26,31.5,36").split(separator: ",").compactMap { Double($0) }
    guard size.count == 2, !times.isEmpty else {
        fputs("lightdancer: bad --size or --at\n", stderr)
        exit(2)
    }
    var source = synthSource()
    if flag("--scripted") {
        source = scriptedSource()
    } else if mode == .mind {
        guard let thought = thoughtSource(replaying: replay) else {
            fputs("lightdancer: cannot read \(replay ?? "")\n", stderr)
            exit(2)
        }
        source = thought
    }
    exit(runSnapshot(dir: dir, width: size[0], height: size[1], times: times, film: film, source: source) ? 0 : 1)
}

// A flag that takes a value and is still here was given without one. Say so: falling through would open
// the performance instead of doing what was asked.
for name in ["--mode", "--session", "--replay", "--dance", "--check", "--snapshot"] where args.contains(name) {
    fputs("lightdancer: \(name) needs a value\n", stderr)
    exit(2)
}

let windowed = flag("--windowed")
let display = value("--display").flatMap { Int($0) }

// What the running mode needs kept alive. Only `enter` touches these, on the main thread.
let stage = Stage()
var tap: SystemAudioTap?
var follower: SessionFollower?

/// Leaves whatever was running and starts `mode` from rest. A mode that is not showing does nothing:
/// no audio is captured and no file is followed behind the scenes.
func enter(_ mode: Mode) {
    tap?.stop(); tap = nil
    follower?.stop(); follower = nil
    switch mode {
    case .music:
        let analyzer = Analyzer()
        // Started on entry, not at launch: the permission prompt then belongs to a running app,
        // and the other modes never ask for it.
        let capture = SystemAudioTap { samples, rate in analyzer.push(samples, sampleRate: rate) }
        do { try capture.start() } catch {
            fputs("lightdancer: could not capture system audio: \(error)\n" +
                  "  Check with: open build/Lightdancer.app --args --probe\n", stderr)
        }
        tap = capture
        stage.perform { dt in analyzer.advance(dt: dt) }
    case .mind:
        if let replay {
            if let thought = thoughtSource(replaying: replay) {
                stage.perform(thought)
                print("mind: replaying \(replay)")
            } else {
                stage.perform { _ in Features() }
                fputs("lightdancer: cannot read \(replay)\n", stderr)
            }
            return
        }
        let mind = Mind()
        stage.perform { dt in mind.advance(dt: dt) }
        guard let path = session ?? newestSession() else {
            fputs("lightdancer: no Claude Code session found under ~/.claude/projects\n", stderr)
            return
        }
        follower = SessionFollower(path: path) { mind.push($0) }
        if follower == nil { fputs("lightdancer: cannot read \(path)\n", stderr) } else { print("mind: following \(path)") }
    case .test:
        stage.perform(synthSource())
    }
}

runApp(mode: mode, enter: enter, source: stage.features, display: display, windowed: windowed, film: film)
