# Lightdancer mind mode: design

Status: approved 2026-12-21. Size: a small change (one new Swift file, one flag, one script; renderer
and shaders untouched).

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

## Later

- The stream tap, for token cadence.
- A local-model tap that sends `h`, so `order` becomes measured certainty. Further in: how far back
  attention reaches, the layer at which the answer settles, and probe directions.
- Subagents, once there is a record of them to tap. They would drive `treble`, and so the sparks.
- Colour from the meaning of visible text, using on-device sentence embeddings. This reads content, so
  it would be opt-in.
- Mind-only visuals, which need renderer changes: an inward ring when a result returns, the two thread
  families as private and public voice, subagents as satellite bodies.
