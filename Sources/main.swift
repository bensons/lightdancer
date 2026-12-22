import Foundation

// Lightdancer: listens to what this Mac is playing and answers in light.
//
//   (no flags)        live: system audio -> fullscreen
//   --synthetic       built-in test music instead of system audio (silent, needs no permission)
//   --mind            a reasoning model at work instead of music: events on stdin, sent by mind-tap.sh
//   --windowed        start in a window instead of fullscreen
//   --display N       which screen to perform on (0 = main)
//   --dance NAME      which dance: threads (default) or film; Space switches while it runs
//   --probe           check that system audio can be captured, report, and quit
//   --tap-with-output fallback capture layout, if --probe reports no callbacks (read in SystemAudioTap)
//   --selftest        run the self-checks (audio analysis, then mind), exit 0 or 1
//   --snapshot DIR    render stills offline as PNGs   [--scripted | --mind [--stdin]] [--dance NAME] [--size WxH] [--at s,s,...]
//                     --mind renders the scripted test thought; with --stdin, the events piped in (a replay)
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

let analyzer = Analyzer()

/// Test music -> analyzer -> features, paced by the frames that ask for it.
func synthSource() -> (Double) -> Features {
    let synth = Synth()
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

/// For stills of mind mode, played on the frames' own clock: the scripted test thought in Mind.swift,
/// or (piped) every event on stdin, read to its end before the first frame.
func thoughtSource(piped: Bool) -> (Double) -> Features {
    let mind = Mind()
    if piped {
        while let line = readLine() { mind.push(line: line) }
        mind.close()
    } else {
        Mind.testThought().forEach { mind.push($0) }
    }
    return { dt in mind.advance(dt: dt) }
}

let mindMode = flag("--mind")
let dance = value("--dance") ?? "threads"
if dance != "threads" && dance != "film" { fputs("lightdancer: no dance called \(dance); dancing threads\n", stderr) }
let film = dance == "film"

if flag("--selftest") {
    let audio = runSelfTest(), mind = runMindSelfTest()   // run both, whatever the first says
    exit(audio && mind ? 0 : 1)
}
if flag("--probe") { runProbe() }

if let dir = value("--snapshot") {
    let size = (value("--size") ?? "1280x720").split(separator: "x").compactMap { Int($0) }
    let times = (value("--at") ?? "2,9,16,16.1,16.4,26,31.5,36").split(separator: ",").compactMap { Double($0) }
    guard size.count == 2, !times.isEmpty else {
        fputs("lightdancer: bad --size or --at\n", stderr)
        exit(2)
    }
    let source = mindMode ? thoughtSource(piped: flag("--stdin")) : (flag("--scripted") ? scriptedSource() : synthSource())
    exit(runSnapshot(dir: dir, width: size[0], height: size[1], times: times, film: film, source: source) ? 0 : 1)
}

let windowed = flag("--windowed")
let display = value("--display").flatMap { Int($0) }

if mindMode {
    // Before the audio tap exists, so mind mode never asks for the audio permission.
    let mind = Mind()
    runApp(source: { dt in mind.advance(dt: dt) }, display: display, windowed: windowed, film: film) {
        Thread.detachNewThread {
            while let line = readLine() { mind.push(line: line) }
            mind.close()             // the tap ended (or there never was one): withdraw to the ember
        }
    }
}

if flag("--synthetic") {
    runApp(source: synthSource(), display: display, windowed: windowed, film: film, didLaunch: {})
}

let tap = SystemAudioTap { samples, rate in analyzer.push(samples, sampleRate: rate) }
runApp(source: { dt in analyzer.advance(dt: dt) }, display: display, windowed: windowed, film: film) {
    // Started after launch so the permission prompt belongs to a running app.
    do { try tap.start() } catch {
        fputs("lightdancer: could not capture system audio: \(error)\n" +
              "  Check with: open build/Lightdancer.app --args --probe\n", stderr)
    }
}
