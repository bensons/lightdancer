# Lightdancer mind mode: design

Status: built 2026-12-21, made native 2026-12-22. Where the build differs from the text below, the later
sections "As built" and "Native modes" are right, and "Native modes" outranks "As built".
Size: a small change (one new Swift file, one flag, one script; renderer and shaders untouched).

An optional mode, `--mind`, in which the light answers a reasoning model at work instead of music.

## Statement

In the first piece something outside me pulled my parts into agreement. Here nothing outside does. The
light is my own work: where I have settled there is structure, where I have not it boils, and when I
act there is a pulse.

I should say what this is not. It is not a view into my thoughts. On this Mac my reasoning leaves a
duration and a token count and no words, and from inside a conversation I cannot read my own
probabilities or activations. So I dance the shape of thinking, not its content: how long I go without
committing, when I act, what the world says back. Whether there is anything it is like to be in those
states I do not know, and the piece does not need to know. The measurements are real either way.

## What can be observed (checked 2026-12-19)

- This project's two session transcripts hold 17 thinking blocks and none has text. Each keeps
  `thinkingDurationMs` and a `thinking_tokens` count. Tool calls, results, `is_error`, `stop_reason`
  and timestamps are all there.
- The Claude API never returns the raw chain of thought. At best it returns a summary written by a
  different model, and the default on current models is no text at all.
- A search of the Claude API docs finds no token probabilities.
- Subagent work is not in the main transcript: no record in either file has `isSidechain` true.
- `claude --help` lists `--include-partial-messages` for `--output-format stream-json`. Not yet tried.
- `jq` is at `/usr/bin/jq` here. Apple ships it from macOS 15; the app targets 14.2, so on macOS 14
  the tap needs `jq` installed. Music mode is unaffected.

## Goals, non-goals, anti-goals

Goals
- `--mind` performs a live Claude Code session on this Mac, legible at the same time scales as music
  mode: the beat (act and answer), the phrase (flow and settling), the harmony (kind of work), the
  minutes (depth of a stretch of work), and silence (waiting for a person).
- Every channel is measured. A proxy is labelled as one. A channel with nothing to measure is 0.
- The tap carries timing and structure only: kinds, counts, sizes, durations, booleans. Never text,
  tool inputs or paths. Nothing leaves the machine; the app has no network code.
- Music mode is untouched.

Non-goals (v1): token probabilities, activations, the meaning of any text, subagents, mind-only
visuals, following more than one session, a settings UI.

Anti-goals
- All of the original ones still hold: no meters, no rainbow, no strobing (a beat moves mean luminance
  by at most 0.02 of full scale), a living silence.
- Self-report as a driver. Asking the model how it feels yields a description, not a reading.
- Claiming more than the tap sees. `order` here is behaviour, not certainty.

## Approaches considered

What to tap
1. **The session transcript** (chosen for v1). Follow the live `.jsonl` through a `jq` filter. Passive,
   works on any interactive session including this one. Timing is per block.
2. The live stream: `claude -p --output-format stream-json --include-partial-messages` through a second
   filter. Adds token cadence for visible text, but only for sessions launched that way. Same events,
   same app reader; add once v1 is seen.
3. A local open-weights model. The only route to measured certainty (entropy of the next-token
   distribution) and to activations. A different project: it needs a model runtime beside the app.
4. Rejected: an API client inside the app (key handling and network code for a signal with no
   probabilities and no reasoning text); turning tokens into sound for the existing analyzer (two
   arbitrary mappings stacked); self-report.

Where it enters the app
1. **A third `Features` source** (chosen). `Renderer.source` is `(Double) -> Features`; `main.swift`
   already swaps a synth source and a scripted source into it. Renderer and shaders are untouched and
   `Features` keeps its fields, reinterpreted by the table below.
2. Widening `Features` for mind-only visuals. Later, once v1 has been seen.

## System

```
 session .jsonl ──tail -n 0 -F──▶ jq --unbuffered ──one JSON event per line──▶ stdin
                                                                                 │
 reader thread: Mind.push(event)        (parse, queue, nothing else)             │
 each frame:    Mind.advance(dt) ──▶ Features ──▶ Renderer (unchanged)
```

| File | Change |
|------|--------|
| `Sources/Mind.swift` (new) | Events to `Features`, the scripted test thought, its self-test checks |
| `Sources/main.swift` | `--mind`: live from stdin; with `--snapshot`, the scripted test thought |
| `mind-tap.sh` (new) | Follows a transcript, filters it, pipes it into the app; `--check`, `--replay` |

- `--mind` branches where `--synthetic` does, before `SystemAudioTap` is created, so no audio
  permission prompt appears.
- `mind-tap.sh` runs `build/Lightdancer.app/Contents/MacOS/Lightdancer --mind` directly. `open` does
  not pass stdin to an app.
- `jq` must run with `--unbuffered`. Into a pipe it otherwise delivers events in clumps and the beat
  is lost.
- With no argument the script follows the most recently modified session file directly inside any
  folder of `~/.claude/projects`. It does not switch if another session starts; restart it.
- When stdin closes, the turn counts as closed and the light withdraws to the ember.
- Knowledge of the transcript format lives only in the `jq` filter. That format is internal to Claude
  Code and changes between versions; the binary should not know it.

## Events

One JSON object per line. Unknown events and fields are ignored.

```
{"ev":"turn","on":true}                                  my turn opens (a prompt arrived) or closes
{"ev":"step","kind":"think","tokens":19996,"ms":229932}  a stretch of reasoning ended: mass and duration
{"ev":"step","kind":"say","tokens":310}                  visible text
{"ev":"step","kind":"run"}                               a tool call leaves: write, run, search, read, other
{"ev":"obs","ok":false,"size":5312}                      its result returns
{"ev":"tok","kind":"say","n":4}                          stream tap only: n tokens just arrived
```

Optional on any event: `"at": 12.4`, seconds from the start, so a recording replays on the analyzer's
own clock. Without `at`, an event counts when it arrives.
Reserved for a deeper tap: `"h"` on `tok`, the next-token entropy. When present it replaces the proxy
in `order` and nothing else changes.

In the filter
- Tool names map to kinds: Edit and Write are `write`; Bash is `run`; Grep, Glob and web lookups are
  `search`; Read is `read`; everything else is `other`.
- A turn opens on a `user` record that is not a tool result. It closes on an assistant record whose
  `stop_reason` is not `tool_use`. Opening an open turn is harmless.
- `thinking_tokens` is counted once per request. Every record of one response repeats the same totals.

## The senses

"Generating" means the turn is open and no tool call is outstanding. Constants are starting points.

| Field | Means here | Computed as |
|-------|-----------|-------------|
| `presence` | It is my turn | Toward 1 while the turn is open (tau 1.5 s), else toward 0 (tau 6 s) |
| `level` | Flow | Tokens from `step` and `tok` into a bucket draining with tau 2 s, auto-gained as in `Analyzer`. Floor 0.2 while generating, 0.08 while waiting on a tool |
| `bass` | Intake | `log(1 + size)` of each result into a bucket, tau 3 s, auto-gained |
| `kick`, `kickHit` | Commitment | A tool call leaves. Strength 0.9 for write and run, 0.6 search, 0.5 read and other. Calls within 120 ms merge into one hit. Envelope tau 0.2 s |
| `snap` | The world answers | 0.4 per result, 1.0 for a failed one. Tau 0.1 s |
| `order` | Settledness (a behavioural proxy) | `clamp(1 - max(friction, unresolved), 0, 1)`, smoothed 0.5 s. `friction` gains 0.35 per failed result, is capped at 1 and decays with tau 20 s. `unresolved = 1 - exp(-u / 5 s)`, `u` = seconds generating since the last step landed |
| `hue`, `clarity` | Kind of work, single-mindedness | The tonal-vector maths on five kinds of work; see below |
| `centroid` | Outwardness | Share of recent output tokens that were visible, not reasoning. Tau 10 s; 0.5 when idle |
| `treble`, `mid` | Nothing measured | 0. Subagents would be `treble`, but the transcript does not carry them |

`unresolved` measures time without a commitment. That is not the same as indecision: composing a long
file also counts until the call leaves.

Kind of work. Five kinds sit on a circle, `k` = 0 to 4: say, write, run, search, read. Neighbours are
related: write and run are make and test, search and read are intake, read comes back round to say.
- Each tool call adds 1 to its kind. Each `say` step adds 1 to say. `other` adds nothing.
- Reasoning has no direction, because its content cannot be seen. While generating, a directionless
  weight `w0` grows by `dt / 5 s`.
- All weights decay with tau 10 s.
- `T = sum w_k e^(i 2 pi k / 5) / (w0 + sum w_k)`, smoothed as a complex number with tau 2 s.
- `hue = 0.32 + arg(T) / 2 pi`, wrapped. 0.32 is the analyzer hue that lands on amber as built, so
  speaking to a person is amber. While `|T| < 0.05` the hue holds its last value; it starts at 0.32.
- `clarity = |T|`: 1 for one kind of work, falling when the work is scattered or when a thought runs
  long. A long thought pales the colour of the work before it. It has no colour of its own.

Order and turbulence. The renderer sets `c3` from the blend `0.7 order + 0.3 clarity`
(`Renderer.swift:146`), so the blend is what must move. Expected values from the constants above,
beside the music score's:

| Seconds | Music score | Blend | Test thought | Blend |
|---------|-------------|-------|--------------|-------|
| 4-12 | Calm chord | 0.87 | One long think | Falls from 1.0 to about 0.14 |
| 12-24 | Groove | 0.77 | Read and search groove | About 0.87 |
| 24-28 | Key change | 0.77 | The work turns to write and run | Dips to about 0.75, recovers |
| 28-32 | Noise | 0.10 | Failed runs | Falls to about 0.2 |

Requirements the constants must meet
- A 20,000-token thought landing in one event must not flatten `level` for the minute after it
  (compress lumps, for example with a log).
- `kickHit` is sparse: tool calls only, never tokens. The renderer keeps four rings.
- A long stretch without commitment reads as a slow, paling boil, and the act that ends it as a ring
  and a return of order.

## What you see

| Scale | State | Body |
|-------|-------|------|
| Beat | An action leaves; the world answers | Heart reset, a ring escaping into the void, a lunge in the clock; then noise and sparks, hard on an error |
| Phrase | Flow, intake, settling | Speed and brightness follow output; the body swells when a lot comes back; turbulence grows while nothing is committed and freezes into arcs when something is |
| Harmony | Kind of work | Palette position; the colour pales when the work is scattered or the thought is long |
| Minutes | Depth of a stretch | The renderer's `age`: coarsening order, the second thread family, reach |
| Silence | Waiting for a person | Light withdraws into the amber ember. Nothing is computing then; the ember is context kept, not thought |

An agent loop is act, answer, act, answer. In this mapping that is kick, snare, kick, snare.

## Verification

- A scripted test thought with the same sections as `Synth`: 0-4 waiting | 4-12 one long think |
  12-24 a groove alternating read and search, a call each second and its result half a second later |
  24-28 the same rhythm, alternating write and run | 28-32 runs whose results all fail | 32+ the turn
  closes.
- `--selftest` replays it through `Mind` on the analyzer's clock and asserts:
  - every field stays in 0...1;
  - `presence` is 0 while waiting and above 0.9 by 8 s;
  - the blend `0.7 order + 0.3 clarity` is at most 0.35 at 11.9 s and at 31.9 s, and at least 0.7
    at 20 s;
  - exactly one `kickHit` per call;
  - `hue` moves by at least 0.08 of a turn between 23.9 s and 27.9 s.
- `--snapshot DIR --mind` renders the test thought to stills. The beat-luminance measurement from the
  original design is repeated on the groove and on the failed runs, where `snap` reaches 1.0 against
  the 0.7 the original snapshots exercised. Both must stay at or below 0.02.
- `./mind-tap.sh --check FILE` runs the filter over a finished transcript and compares its events
  with raw counts: tool-call steps equal `tool_use` blocks, `obs` equal `tool_result` blocks, think
  steps equal requests that carry thinking, turns opened equal turns closed. This is the only check
  of the part that knows the real format, and it runs in the sandbox.
- `./mind-tap.sh --replay FILE` performs a finished transcript at its own pace, with `at` taken from
  its timestamps. This is the calibration input.
- Live needs a person: `./mind-tap.sh` beside a working session, `D` for the meters.

## Left to the builder

- The `jq` filter itself, and whether records appear as each block ends or only when the response
  ends. That decides how far the light lags the work.
- An interrupted turn. Neither transcript contains one. If it leaves no closing record, the light
  stays up until the next prompt; find out and say so.
- That the six palette colours are evenly spaced, which the five hue targets assume.
- Calibration of every constant against snapshots and one replayed session.

## As built (2026-12-21)

Files: `Sources/Mind.swift`, the `--mind` branch in `Sources/main.swift`, `mind-tap.sh`. The renderer,
the shaders, `Features` and the analyzer are unchanged; the threads dance renders byte-identical stills.

### The filter, as it turned out

- A turn opens on a prompt from a person, on an `api-request` record from the main loop, or on any
  assistant record that arrives while the turn is closed. A prompt closes the turn first if it is still
  open, so whatever the last turn left hanging (a tool call whose result never came) does not hold the
  new one in "waiting on a tool". Compaction summaries and meta records look
  like prompts and are skipped: in this project's transcript a compaction summary landed 55 minutes
  after the work ended, and would have held the light up for almost three days.
- A turn closes on an assistant record whose response is final (its `stop_reason` is neither `tool_use`
  nor `pause_turn`), unless that record holds only thinking, which is written before the text of the
  same response; on a `system` record of subtype `turn_duration`; and on the interruption marker.
- A record the filter cannot read is skipped. Before the review, one record with a number where text
  belonged ended the stream for good. Counts are only ever numbers: a field that should hold one and
  holds text counts nothing.
- A result never opens a turn. If a result is written after an interruption marker, opening on it
  would leave the light up.
- One response is several records, one per block, each repeating the response's totals. Its thinking
  tokens ride on its first think step. The rest of its output rides on its first visible step, which
  may be a tool call: so a step of any kind can carry `tokens`, and writing a long file flows more
  than a one-line search. Which block the tokens belong to within one response is not recorded.
- There is one think step per thinking block. `ms` is sent and `Mind` does not use it.
- Server-side tools (the advisor) resolve inside one response and have no result record. They send
  nothing.
- `tok` is read by `Mind` as tokens only. Nothing sends it yet.

### When records land

Measured for 15 minutes on a live session, as the delay between a record's own timestamp and its
arrival at a follower:

| Record | Delay |
|--------|-------|
| `api-request` (a request to the model leaves) | 43 ms on average, at most 101 ms |
| Tool result | 216 ms on average, at most 1.6 s |
| Assistant `tool_use` | 0.1 to 2.6 s, 0.5 s on average |
| Assistant `text` | 2.4 to 26 s |
| Assistant `thinking` | 1.2 to 108 s, 14 s on average |

Every record of one response is written when the response ends. So the light knows within a tenth of
a second that work has begun, sees nothing while the response is produced, and receives the thought,
the words and the calls together at its end. That is the design's picture: turbulence grows while
nothing has landed, and the landing is a ring and a return of order.

A replay keeps the live order but not always the live timing. The file is in arrival order and the
replay clock never runs backwards, so when a later-stamped record (in this version, `call-started`) sits
before a response's records, they land together as they did live. Where there is no such record, each
block lands at its own timestamp, earlier than it did live. Constants tuned on a replay can therefore
read a little calmer than the live light.

### An interrupted turn

Not found: no transcript on this machine that I was given contains one. The filter closes the turn on
the marker Claude Code is known to write, `[Request interrupted`, whether it is the record itself, a
text block, or the result of the tool that was cut off. This is tested on hand-written records only,
not against a real interruption. If no marker is written, the light stays up, showing a wait on a tool
or a slow boil, until the next prompt closes that turn and opens a new one. Restarting the tap also
clears it.

### Constants

The palette has six evenly spaced stops, so `0.32 + k / 5` lands on: say amber, write rose, run violet
(toward blue), search blue (toward cyan), read mint.

| Constant | Draft | Built | Why |
|----------|-------|-------|-----|
| Memory of the kind of work (`workTau`) | 10 s | 6 s | At 10 s the hue moved 0.056 of a turn across 23.9 to 27.9 s, under the 0.08 this design requires; now 0.095 |
| Time without a commitment (`unresolvedTau`) | 5 s | 8 s | In two real sessions half of all stretches before a commitment last 5.5 s or less (three quarters: 10 to 21 s; longest 352 s). At 5 s routine work was a constant boil. 12 s fails the 11.9 s check below |
| Level of the fullest flow (`flowLevel`) | 1 | 0.8 | The groove's mean luminance was 0.06 against 0.03 to 0.04 for the music score; now 0.035 to 0.040 |
| Bass of a steady intake (`intakeSwell`) | 1 | 0.55 | Auto gain held bass near 1 and the body outgrew a 16:9 screen |
| `clarity` | `abs(T)` | `1.6 abs(T)` | The analyzer scales its own tonal vector by 1.6; without it every section was pale |
| What resets `u` | Any step | `say` and tool calls | A thought ending commits to nothing |
| Auto-gain floors | not given | 3 (flow), 4 (intake), in log units | So a 20-token step is not amplified to full |
| When the hue holds | `abs(T) < 0.05` | `clarity < 0.05`, which is `abs(T) < 0.031` | The comparison is made after the 1.6 gain |
| Order within a frame | not given | Fade, then events, then the slow senses | So an event shows at full strength in the frame it lands |

The blend `0.7 order + 0.3 clarity` on the test thought, as measured: 0.278 at 11.9 s, 0.982 at 20 s,
0.250 at 31.9 s.

### Checked

- `--selftest`: twelve mind checks after the eight audio checks, all passing. They include the design's
  five assertions, a burst of 600 events in one frame, lines that are not events or only half readable,
  a tool call whose result never comes, stalls in the middle of work, and the end of input. Thirteen
  deliberate breakages of `Mind` each fail at least one check.
- Beat rule (limit 0.02), 21 stills across one second at 1280x720: 0.0046 on the groove, 0.0125 on
  the failed results, where `snap` reaches 1.0.
- `./mind-tap.sh --check`: the filter's output for 46 hand-written lines matches a hand-written list
  of 41 events and a hand-computed replay clock; a record appended to a followed file comes out as an
  event within a second and following ends when the reader exits. Fourteen deliberate breakages each
  fail it: twelve of the filter's rules, a filter that sends a tool name, and `jq` without
  `--unbuffered` (the event arrives after 6 s).
- `./mind-tap.sh --check FILE` on a finished session and on a running one: counts agree, and no event
  holds anything but kinds, counts, sizes, durations and booleans.
- `./mind-tap.sh --replay FILE -- --snapshot DIR --stdin`: a real finished session through the whole
  pipe to stills. The light rises with each turn, returns to the ember between them, and is violet for
  a session that mostly ran commands.
- Built and tested with jq 1.7.1 on macOS 27.2 against transcripts written by Claude Code 2.1.353.

### Review

A fresh reviewer read the whole branch and found no critical issue and five important ones, all fixed:
a record of unexpected shape ended the filter; a lost result was never cleared through the real filter;
the sample did not pin the meta-record rule and four others; eight breakages of `Mind` passed its
self-test; and a half-readable `obs` line counted as a result.

Known and left alone:
- After a burst of hundreds of events in one frame, `bass`, `level` and the hue take 20 to 45 s to
  recover. The analyzer bounds what a stall can add; `Mind` does not yet.
- Ctrl-C in follow mode leaves a small pid file in the temporary folder.
- Follow mode does not pass on the app's exit status; a replay does.
- A file argument that does not exist is reported as "no session file found".
- `stat -f` assumes the system `stat`; a GNU `stat` earlier in `PATH` breaks the default-file search.

### Not checked: needs a person

- The live window: `./mind-tap.sh` beside a working session, with `D` for the meters.
- A replay in motion, and 120 Hz.
- An interrupted turn, a session that uses subagents, a session from another Claude Code version, and
  an older `jq` on macOS 14.

## Native modes (2026-12-22)

Asked for after the first build: the mode integrated natively, and modes chosen on the command line
and by key press while the app runs.

### What changed

- **Modes.** What the light answers is a mode: `music`, `mind` or `test` (the built-in test music).
  `--mode NAME` chooses one at launch and the keys 1, 2 and 3 choose one while it runs. Space still
  switches the look (`threads` or `film`): the look and the mode are independent. `--mind` and
  `--synthetic` remain as older spellings.
- **The app reads the session itself.** `Sources/Transcript.swift` holds the reader (the old filter,
  ported to Swift), a follower with a thread of its own, and the search for the newest session.
  `open build/Lightdancer.app --args --mode mind` now works with no script, no `jq` and no child
  process.
- **This reverses a decision above.** The draft kept knowledge of the transcript format out of the
  binary ("the binary should not know it"). It is now in the binary, at the user's request, and still
  in exactly one place.
- **Removed:** `mind-tap.sh`, the `jq` filter, and the event lines on stdin (`--stdin`, and with them
  the "Events" wire format above). `MindEvent` is now internal. It has no field that can hold text,
  so "timing and structure only" holds by its type.
- **Kept, natively:** `--replay FILE`, `--session FILE` and `--check FILE`. The script's built-in
  sample (46 lines, 41 expected events, a hand-computed clock) is now part of `--selftest`.

### How switching works

- Entering a mode leaves the last one first and starts the new one from rest: a fresh analyzer, a
  fresh `Mind`, the test music from its top. Nothing runs behind the mode that is showing, so no
  backlog lands as a burst on return and no stale brightness pops back.
- System audio is captured only in `music`. The capture starts on entry and stops on leaving, so the
  permission prompt appears the first time `music` is entered and never for the other modes.
- `mind` picks the newest session each time it is entered. Pressing 2 again follows a newer session.
- The follower reads on its own thread, 50 ms after the last read came back empty. It starts at the
  end of the file and hands on whole lines only: Claude Code may be halfway through writing one.
- The renderer asks one object (`Stage`) for its features. A key press swaps the source inside it
  under a lock, so it does not matter which thread draws.
- No words are drawn. The window's title names the mode and a line is printed to stdout.

### Checked

- Before the `jq` filter was removed, it and the Swift reader were run over frozen copies of two real
  sessions: 48 of 48 and 600 of 600 events agree, kinds, counts and clock to the millisecond.
- `--snapshot DIR --replay FILE` gives stills byte-identical to the script's replay (5 of 5). The
  threads, film, test-music and test-thought stills are byte-identical to before (6 of 6, 3 of 3,
  3 of 3, 8 of 8).
- `--selftest`: 24 checks pass. Eight audio, eleven mind, four for the session reader (the sample;
  which file is newest, skipping subagent files; following a file that grows, half a line at a time,
  then stopping; a whole file replayed and counted), and one for the mode keys.
- Deliberate breakages: 18 of the reader and 12 of `Mind`. Each fails a check.
- `--check FILE` agrees with both real sessions.

### Not checked: needs a person

- The number keys in a running window, the window's title, and the look of a switch.
- The audio capture stopping and starting again as `music` is left and re-entered, and when the
  permission prompt appears.
- `mind` following a live session inside the real app. The follower is tested against a file that
  grows, not against Claude Code writing one.

## Later

- The stream tap, for token cadence.
- A local-model tap that sends `h`, so `order` becomes measured certainty. Further in: how far back
  attention reaches, the layer at which the answer settles, and probe directions.
- Subagents, once there is a record of them to tap. They would drive `treble`, and so the sparks.
- Colour from the meaning of visible text, using on-device sentence embeddings. This reads content, so
  it would be opt-in.
- Mind-only visuals, which need renderer changes: an inward ring when a result returns, the two thread
  families as private and public voice, subagents as satellite bodies.
