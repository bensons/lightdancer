import Foundation

// The only code that knows the shape of Claude Code's session transcript: the .jsonl file it keeps for each
// session in a folder under ~/.claude/projects. That format is internal to Claude Code and changes between
// versions; these rules were read off transcripts written in December 2026.
// The file is read on this Mac and nothing is kept from it but kinds, counts, sizes and timing:
// a MindEvent has no field that could hold text.

/// Turns transcript lines into Mind's events. Feed it every line in order: it remembers the turn.
struct TranscriptFilter {
    /// In a replay, a wait longer than this many seconds is shortened to it.
    static let gap = 20.0
    /// Stamp each event with its place on the replay clock (for a finished session).
    var replay = false

    private var open = false                       // is a turn open?
    private var thought: String?, rest: String?    // the responses whose thinking and visible tokens are counted
    private var clock = 1.0, last: Double?         // the replay clock, and the latest timestamp seen

    mutating func events(from line: Data) -> [MindEvent] {
        // The format changes between versions. A line this cannot read is skipped, not fatal:
        // one odd record must not end the performance.
        guard let r = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              !Self.isTrue(r["isSidechain"]) else { return [] }
        let message: [String: Any]?
        switch r["message"] {
        case nil, is NSNull: message = nil
        case let m as [String: Any]: message = m
        default: return []
        }
        let content = message?["content"]
        let blocks = content as? [Any] ?? []
        func type(_ block: Any) -> String { (block as? [String: Any])?["type"] as? String ?? "" }

        // The replay clock: it follows the timestamps, never runs backwards, and shortens long waits.
        if let ts = Self.seconds(r["timestamp"]) {
            if let last { clock += min(max(ts - last, 0), Self.gap) }
            last = max(last ?? ts, ts)
        }

        var out: [MindEvent] = []
        /// A turn event is only sent when the turn really changes.
        func turn(_ on: Bool) {
            if open != on { open = on; out.append(MindEvent("turn", on: on)) }
        }

        switch r["type"] as? String {
        case "user":
            let results = blocks.compactMap { $0 as? [String: Any] }.filter { $0["type"] as? String == "tool_result" }
            for result in results {
                out.append(MindEvent("obs", ok: !Self.isTrue(result["is_error"]), n: Self.size(result["content"])))
            }
            if Self.interrupted(content) {
                turn(false)
            } else if results.isEmpty && !Self.isTrue(r["isMeta"]) && !Self.isTrue(r["isCompactSummary"]) {
                // A person asking. (A result never opens a turn, and neither does a meta record or a compaction
                // summary: nobody starts working.) Closing first ends whatever the last turn left hanging,
                // such as a tool call whose result never came.
                turn(false); turn(true)
            }
        case "api-request":
            // A request to the model has just left. This lands within a tenth of a second, so the light knows
            // the work has begun long before anything comes back.
            if Self.mainLoop(r["querySource"]) { turn(true) }
        case "system":
            if r["subtype"] as? String == "turn_duration" { turn(false) }
        case "assistant":
            let id = message?["id"].flatMap { $0 is NSNull ? nil : "\($0)" } ?? ""
            let usage = message?["usage"] as? [String: Any] ?? [:]
            let all = Self.count(usage["output_tokens"])
            let thinking = Self.count((usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"])
            let stop = message?["stop_reason"] as? String ?? "tool_use"
            // One response is several records, one per block, each repeating the totals: count them once.
            for block in blocks {
                switch type(block) {
                case "thinking":
                    turn(true)
                    out.append(MindEvent("step", kind: "think", n: thought == id ? 0 : thinking))
                    thought = id
                case "text", "tool_use":
                    turn(true)
                    let kind = type(block) == "text" ? "say" : Self.work((block as? [String: Any])?["name"])
                    out.append(MindEvent("step", kind: kind, n: rest == id ? 0 : max(all - thinking, 0)))
                    rest = id
                default:
                    break    // server-side tools (the advisor) resolve inside the response: no step, no result
                }
            }
            // The response is over and no tool is running. A record holding only thinking says so too, but it
            // is written before the words of the same response, so it does not close the turn.
            let onlyThinking = !blocks.isEmpty && blocks.allSatisfy { type($0) == "thinking" }
            if stop != "tool_use" && stop != "pause_turn" && !onlyThinking { turn(false) }
        default:
            break
        }

        if replay {
            let at = (clock * 1000).rounded() / 1000
            for i in out.indices { out[i].at = at }
        }
        return out
    }

    /// The kind of work a tool does.
    private static func work(_ name: Any?) -> String {
        switch name as? String {
        case "Edit", "Write", "NotebookEdit": return "write"
        case "Bash": return "run"
        case "Grep", "Glob", "WebSearch", "WebFetch", "ToolSearch": return "search"
        case "Read": return "read"
        default: return "other"
        }
    }

    /// JSON true, and nothing else.
    private static func isTrue(_ any: Any?) -> Bool {
        guard let n = any as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID() && n.boolValue
    }

    /// Only numbers count: if a field that should hold one ever holds text, it counts nothing.
    private static func count(_ any: Any?) -> Double {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return 0 }
        return min(max(n.doubleValue, 0), 1e9)
    }

    /// How much came back: characters of text. Images and other blocks count nothing.
    private static func size(_ content: Any?) -> Double {
        if let text = content as? String { return Double(text.unicodeScalars.count) }
        return (content as? [Any] ?? []).reduce(0) {
            $0 + Double((($1 as? [String: Any])?["text"] as? String)?.unicodeScalars.count ?? 0)
        }
    }

    /// Text is looked at in one place only, to recognise the marker Claude Code writes when a turn is interrupted:
    /// as the record itself, as a text block, or as the result of the tool that was cut off.
    private static func interrupted(_ content: Any?) -> Bool {
        let marker = "[Request interrupted"
        if let text = content as? String { return text.hasPrefix(marker) }
        return (content as? [Any] ?? []).contains { block in
            guard let block = block as? [String: Any] else { return false }
            if (block["text"] as? String)?.hasPrefix(marker) == true { return true }
            return block["type"] as? String == "tool_result" && (block["content"] as? String)?.hasPrefix(marker) == true
        }
    }

    /// Requests from the main loop, not side requests such as a compaction.
    private static func mainLoop(_ source: Any?) -> Bool {
        switch source {
        case nil, is NSNull: return true
        case let name as String: return name.hasPrefix("repl_main_thread")
        case let n as NSNumber: return CFGetTypeID(n) == CFBooleanGetTypeID() && !n.boolValue
        default: return false
        }
    }

    /// Seconds since 1970 with the fraction, from "2026-12-22T04:09:35.284Z"; nil for anything else.
    private static func seconds(_ any: Any?) -> Double? {
        guard let text = any as? String, text.hasSuffix("Z") else { return nil }
        let parts = text.dropLast().split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        func digits(_ s: Substring) -> Bool { !s.isEmpty && s.allSatisfy { ("0"..."9").contains($0) } }
        var fraction = 0.0
        if parts.count == 2 {
            guard digits(parts[1]), let f = Double("0." + parts[1]) else { return nil }
            fraction = f
        }
        var time = tm()
        let whole = String(parts[0]).withCString { c -> Bool in
            guard let end = strptime(c, "%Y-%m-%dT%H:%M:%S", &time) else { return false }
            return end.pointee == 0
        }
        return whole ? Double(timegm(&time)) + fraction : nil
    }
}

/// The most recently modified session file directly inside any folder of `root`.
/// Subagents' own files (agent-*.jsonl, kept beside the sessions by some versions) are not sessions.
func newestSession(under root: String = NSHomeDirectory() + "/.claude/projects") -> String? {
    let fm = FileManager.default
    var best: (path: String, date: Date)?
    for folder in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
        for name in (try? fm.contentsOfDirectory(atPath: root + "/" + folder)) ?? []
        where name.hasSuffix(".jsonl") && !name.hasPrefix("agent-") {
            let path = root + "/" + folder + "/" + name
            guard let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { continue }
            if best == nil || date > best!.date { best = (path, date) }
        }
    }
    return best?.path
}

/// Follows a session file as Claude Code appends to it and hands on the events, until `stop()`.
/// It has a thread of its own: a line can be megabytes long, and none of this belongs on the render thread.
final class SessionFollower {
    private let thread: Thread

    /// nil if the file cannot be opened. `emit` is called on the follower's thread.
    init?(path: String, emit: @escaping (MindEvent) -> Void) {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        file.seekToEndOfFile()                     // only what is written from now on
        thread = Thread {
            var filter = TranscriptFilter(), pending = Data()
            while !Thread.current.isCancelled {
                guard let chunk = try? file.read(upToCount: 1 << 16), !chunk.isEmpty else {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                pending.append(chunk)
                // Claude Code may be halfway through writing a line: only whole lines are read.
                var start = pending.startIndex
                while let end = pending[start...].firstIndex(of: 0x0A) {
                    filter.events(from: pending[start..<end]).forEach(emit)
                    start = end + 1
                }
                pending.removeSubrange(pending.startIndex..<start)
            }
        }
        thread.start()
    }

    func stop() { thread.cancel() }
    deinit { thread.cancel() }
}

/// The lines of a file, without loading a second copy of it; nil if it cannot be read.
private func lines(of path: String) -> [Data]? {
    (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))?.split(separator: 0x0A)
}

/// A whole session file as events on the replay clock; nil if it cannot be read.
func replayEvents(path: String) -> [MindEvent]? {
    guard let lines = lines(of: path) else { return nil }
    var filter = TranscriptFilter()
    filter.replay = true
    return lines.flatMap { filter.events(from: $0) }
}

/// What the reader makes of a whole session file, beside counts taken straight from its records.
struct SessionCounts: Equatable {
    var calls = 0, results = 0, thoughts = 0, opened = 0, closed = 0    // events
    var toolUse = 0, toolResult = 0, thinking = 0                       // blocks in the records
}

func countSession(path: String) -> SessionCounts? {
    guard let lines = lines(of: path) else { return nil }
    var counts = SessionCounts(), filter = TranscriptFilter()
    for line in lines {
        for e in filter.events(from: line) {
            switch (e.ev, e.kind) {
            case ("turn", _): if e.on { counts.opened += 1 } else { counts.closed += 1 }
            case ("obs", _): counts.results += 1
            case ("step", "think"): counts.thoughts += 1
            case ("step", "say"): break
            default: counts.calls += 1
            }
        }
        // The same line again, read as plainly as possible: which blocks does it hold?
        guard let r = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              (r["isSidechain"] as? Bool) != true, let role = r["type"] as? String,
              let blocks = (r["message"] as? [String: Any])?["content"] as? [Any] else { continue }
        for block in blocks {
            switch (role, (block as? [String: Any])?["type"] as? String) {
            case ("assistant", "tool_use"): counts.toolUse += 1
            case ("user", "tool_result"): counts.toolResult += 1
            case ("assistant", "thinking"): counts.thinking += 1
            default: break
            }
        }
    }
    return counts
}

/// `--check FILE`: prints the comparison. After a Claude Code update this shows whether the reader still
/// agrees with the files it reads.
func runSessionCheck(path: String) -> Bool {
    guard let c = countSession(path: path) else {
        fputs("lightdancer: cannot read \(path)\n", stderr)
        return false
    }
    var ok = true
    func row(_ name: String, _ detail: String, _ agrees: Bool) {
        print("  \(name.padding(toLength: 11, withPad: " ", startingAt: 0))\(detail)  \(agrees ? "ok" : "MISMATCH")")
        if !agrees { ok = false }
    }
    row("tool calls", "\(c.calls) steps, \(c.toolUse) tool_use blocks", c.calls == c.toolUse)
    row("results", "\(c.results) results, \(c.toolResult) tool_result blocks", c.results == c.toolResult)
    row("thinking", "\(c.thoughts) thoughts, \(c.thinking) thinking blocks", c.thoughts == c.thinking)
    row("turns", "\(c.opened) opened, \(c.closed) closed (a session still running leaves one open)",
        c.opened == c.closed || c.opened == c.closed + 1)
    print(ok ? "check: all passed" : "check: FAILED")
    return ok
}

extension MindEvent {
    /// "step read 60 @7.2": for the self-test and for comparing two readings of one file.
    var summary: String {
        func plain(_ x: Double) -> String { x == x.rounded() && abs(x) < 1e15 ? String(Int(x)) : "\(x)" }
        let what: String
        switch ev {
        case "turn": what = "turn \(on ? "on" : "off")"
        case "obs": what = "obs \(ok ? "ok" : "failed") \(plain(n))"
        default: what = "\(ev) \(kind) \(plain(n))"
        }
        return at.map { "\(what) @\(plain($0))" } ?? what
    }
}

// MARK: - Self-test

/// Hand-written lines in the transcript's shape, one per case the reader must get right. Not from a real session.
/// The first 28 are a plain session. The rest are the awkward cases: a meta record and a late result while nobody
/// is working, records of the wrong shape, a pause, a turn that ends without words, a result that never comes,
/// one record holding two blocks, and both forms of the interruption marker.
private enum Sample {
    static let lines: [String] = [
        #"{"type":"user","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"hello"}}"#,
        #"{"type":"api-request","timestamp":"2026-01-01T00:00:00.400Z","querySource":"repl_main_thread:x"}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:05.000Z","thinkingDurationMs":4000,"message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"thinking"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:05.000Z","thinkingDurationMs":600,"message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"thinking"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:05.500Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:06.000Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Read"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:05.900Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Grep"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:00:06.200Z","message":{"role":"user","content":[{"type":"tool_result","content":"0123456789"}]}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:00:06.500Z","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"content":[{"type":"text","text":"abcde"},{"type":"image"}]}]}}"#,
        #"{"type":"user","isMeta":true,"timestamp":"2026-01-01T00:00:06.500Z","message":{"role":"user","content":[{"type":"text","text":"x"}]}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}],"usage":{"output_tokens":80}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"server_tool_use","name":"advisor"}],"usage":{"output_tokens":80}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"advisor_tool_result"}],"usage":{"output_tokens":80}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:00:08.300Z","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:01:40.000Z","thinkingDurationMs":91000,"message":{"id":"m3","stop_reason":"end_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":900,"output_tokens_details":{"thinking_tokens":700}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:01:40.500Z","message":{"id":"m3","stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":900,"output_tokens_details":{"thinking_tokens":700}}}}"#,
        #"{"type":"system","subtype":"turn_duration","timestamp":"2026-01-01T00:01:40.500Z"}"#,
        #"{"type":"user","isCompactSummary":true,"timestamp":"2026-01-01T00:03:20.000Z","message":{"role":"user","content":"x"}}"#,
        #"{"type":"user","isSidechain":true,"timestamp":"2026-01-01T00:03:20.500Z","message":{"role":"user","content":"x"}}"#,
        #"{"type":"assistant","isSidechain":true,"timestamp":"2026-01-01T00:03:20.600Z","message":{"id":"s1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#,
        #"this line is not JSON"#,
        #"{"type":"api-request","timestamp":"2026-01-01T00:03:21.000Z","querySource":"compact"}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:00.000Z","message":{"role":"user","content":[{"type":"text","text":"again"}]}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:01.000Z","message":{"id":"m4","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Write"}],"usage":{"output_tokens":1200}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:01.000Z","message":{"id":"m4","stop_reason":"tool_use","content":[{"type":"tool_use","name":"SomethingNew"}],"usage":{"output_tokens":1200}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:02.000Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#,
        #"{"type":"api-request","timestamp":"2026-01-01T00:05:02.500Z","querySource":"repl_main_thread"}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:03.000Z","message":{"id":"m5","stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":40}}}"#,
        #"{"type":"user","isMeta":true,"timestamp":"2026-01-01T00:05:04.000Z","message":{"role":"user","content":[{"type":"text","text":"x"}]}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:05.000Z","message":{"role":"user","content":[{"type":"tool_result","content":"late"}]}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:05.100Z","message":"hi"}"#,
        #"{"type":"assistant","timestamp":1767225905,"message":{"id":"m6","stop_reason":"tool_use","content":["bare",7,{"type":"tool_use","name":"Read"}],"usage":"none"}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:06.000Z","message":{"role":"user","content":["bare",{"type":"tool_result","content":[{"type":"text","text":["a","b"]},{"type":"text","text":"abc"}]}]}}"#,
        #"{"type":"assistant","timestamp":"2026-99-99T99:99:99Z","thinkingDurationMs":"SECRET TEXT","message":{"id":"m7","stop_reason":"pause_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":"x","output_tokens_details":{"thinking_tokens":"LEAKED WORDS"}}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:07.000Z","message":{"id":"m7","stop_reason":"pause_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":30}}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:08.000Z","thinkingDurationMs":500,"message":{"id":"m8","stop_reason":"end_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":50,"output_tokens_details":{"thinking_tokens":50}}}}"#,
        #"{"type":"system","subtype":"turn_duration","timestamp":"2026-01-01T00:05:08.200Z"}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:10.000Z","message":{"role":"user","content":"three"}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:11.000Z","message":{"id":"m9","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}],"usage":{"output_tokens":20}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:12.000Z","message":{"role":"user","content":"four"}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:13.000Z","thinkingDurationMs":100,"message":{"id":"m10","stop_reason":"end_turn","content":[{"type":"thinking"},{"type":"text","text":"x"}],"usage":{"output_tokens":70,"output_tokens_details":{"thinking_tokens":10}}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:14.000Z","message":{"role":"user","content":"five"}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:15.000Z","message":{"role":"user","content":"[Request interrupted by user]"}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:16.000Z","message":{"role":"user","content":"six"}}"#,
        #"{"type":"assistant","timestamp":"2026-01-01T00:05:17.000Z","message":{"id":"m11","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Edit"}],"usage":{"output_tokens":15}}}"#,
        #"{"type":"user","timestamp":"2026-01-01T00:05:18.000Z","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"content":"[Request interrupted by user for tool use]"}]}}"#
    ]

    /// What the reader must make of them, each with its place on the replay clock (waits over 20 s shortened).
    static let events: [String] = [
        "turn on @1",
        "step think 300 @6",
        "step think 0 @6",
        "step say 200 @6.5",
        "step read 0 @7",
        "step search 0 @7",
        "obs ok 10 @7.2",
        "obs failed 5 @7.5",
        "step run 80 @9",
        "obs ok 2 @9.3",
        "step think 700 @29.3",
        "step say 200 @29.8",
        "turn off @29.8",
        "turn on @70.8",
        "step write 1200 @71.8",
        "step other 0 @71.8",
        "turn off @72.8",
        "turn on @73.3",
        "step say 40 @73.8",
        "turn off @73.8",
        "obs ok 4 @75.8",
        "turn on @75.8",
        "step read 0 @75.8",
        "obs ok 3 @76.8",
        "step think 0 @76.8",
        "step say 30 @77.8",
        "step think 50 @78.8",
        "turn off @79",
        "turn on @80.8",
        "step run 20 @81.8",
        "turn off @82.8",
        "turn on @82.8",
        "step think 10 @83.8",
        "step say 60 @83.8",
        "turn off @83.8",
        "turn on @84.8",
        "turn off @85.8",
        "turn on @86.8",
        "step write 15 @87.8",
        "obs failed 42 @88.8",
        "turn off @88.8"
    ]
}

/// Assert-based check of the transcript reader. Returns true when everything holds.
func runTranscriptSelfTest() -> Bool {
    var ok = true
    func check(_ n: Int, _ name: String, _ pass: Bool, _ detail: String) {
        print("\(pass ? "PASS" : "FAIL") session \(n) \(name): \(detail)")
        if !pass { ok = false }
    }

    // 1. The sample, event for event and on the replay clock.
    var filter = TranscriptFilter()
    filter.replay = true
    let got = Sample.lines.flatMap { filter.events(from: Data($0.utf8)) }.map(\.summary)
    let firstDiff = Array(zip(got, Sample.events)).firstIndex { $0.0 != $0.1 } ?? min(got.count, Sample.events.count)
    check(1, "sample", got == Sample.events,
          got == Sample.events ? "\(got.count) events from \(Sample.lines.count) lines, as expected"
          : "event \(firstDiff + 1): expected \(firstDiff < Sample.events.count ? Sample.events[firstDiff] : "nothing"), "
            + "got \(firstDiff < got.count ? got[firstDiff] : "nothing") (\(got.count) of \(Sample.events.count) events)")

    // Files on disk, in a folder of their own that is removed at the end.
    let fm = FileManager.default
    let root = (ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()) + "/lightdancer-selftest-\(getpid())"
    defer { try? fm.removeItem(atPath: root) }
    func write(_ name: String, _ text: String = "", age: Double) -> String {
        let path = root + "/" + name
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))   // not createFile: its atomic write is refused in a sandbox
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: path)
        return path
    }
    func append(_ text: String, to path: String) {
        guard let file = FileHandle(forWritingAtPath: path) else { return }
        file.seekToEndOfFile(); file.write(Data(text.utf8)); try? file.close()
    }

    // 2. Which session to follow: the newest, but not a subagent's file and not one in a deeper folder.
    _ = write("one/older.jsonl", age: 300)
    let newest = write("two/newer.jsonl", age: 200)
    _ = write("one/agent-abc.jsonl", age: 100)
    _ = write("two/deeper/newest.jsonl", age: 50)
    _ = write("two/notes.txt", age: 10)
    let picked = newestSession(under: root)
    check(2, "newest session", picked == newest && newestSession(under: root + "/nowhere") == nil,
          "picked \(picked.map { String($0.dropFirst(root.count + 1)) } ?? "nothing"), expected two/newer.jsonl")

    // 3. Following: only what is written after the start, only whole lines, and nothing after stop().
    let prompt = Sample.lines[0], result = Sample.lines[7], marker = Sample.lines[42]
    let live = write("live.jsonl", prompt + "\n", age: 0)       // already there: must not be read
    let lock = NSLock()
    var seen: [String] = []
    func events() -> [String] { lock.lock(); defer { lock.unlock() }; return seen }
    func wait(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end && !done() { Thread.sleep(forTimeInterval: 0.02) }
    }
    let follower = SessionFollower(path: live) { e in lock.lock(); seen.append(e.summary); lock.unlock() }
    wait(0.2)
    append(String(prompt.prefix(40)), to: live)                 // half a line
    wait(0.3)
    let half = events()
    append(String(prompt.dropFirst(40)) + "\n" + result + "\n", to: live)
    wait(2) { events().count >= 2 }
    let whole = events()
    follower?.stop()
    wait(0.2)
    append(marker + "\n", to: live)                             // would close the turn, if anyone were listening
    wait(0.3)
    check(3, "following", follower != nil && half.isEmpty && whole == ["turn on", "obs ok 10"] && events() == whole
          && SessionFollower(path: root + "/nowhere.jsonl") { _ in } == nil,
          "after half a line: \(half); after the rest: \(whole); after stop: \(events().count) events")

    // 4. A whole file: as a replay, and counted against its own records.
    let file = write("sample.jsonl", Sample.lines.joined(separator: "\n") + "\n", age: 0)
    let counts = countSession(path: file)
    let want = SessionCounts(calls: 8, results: 6, thoughts: 6, opened: 8, closed: 8, toolUse: 8, toolResult: 6, thinking: 6)
    check(4, "whole file", replayEvents(path: file)?.map(\.summary) == Sample.events && counts == want
          && replayEvents(path: root + "/nowhere.jsonl") == nil && countSession(path: root + "/nowhere.jsonl") == nil,
          "replay as the sample=\(replayEvents(path: file)?.map(\.summary) == Sample.events) counts=\(counts.map { "\($0)" } ?? "none")")

    print(ok ? "session selftest: all passed" : "session selftest: FAILED")
    return ok
}
