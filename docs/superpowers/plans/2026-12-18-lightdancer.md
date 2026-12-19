# Lightdancer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** A Mac app that captures the Mac's output audio and performs it as light on a fullscreen display.

**Architecture:** A Core Audio process tap copies mono samples into an analyzer's ring buffer. Once per frame the analyzer turns new samples into a `Features` value, and a Metal renderer uses it to step a coupled-oscillator field and draw it. Each stage is one file behind a fixed signature, so the four tasks touch disjoint files.

**Tech Stack:** Swift (language mode 5), AppKit, MetalKit, Accelerate (vDSP), CoreAudio. No third-party dependencies. Built by `./build.sh` (one `swiftc` call, then bundle and ad-hoc sign).

**Spec:** `docs/superpowers/specs/2026-12-18-lightdancer-design.md`

## Global Constraints

- macOS 14.2 or later, Apple silicon. No dependencies, no package manifest, no Xcode project.
- Build with `./build.sh` only. It works inside a sandbox. It produces `build/Lightdancer.app`.
- Metal returns no device inside the sandbox: any command that renders must run outside it.
- Never launch the GUI or `--probe` from an agent: the permission prompt and the window belong to the user.
- `Sources/Features.swift` and `Sources/main.swift` are the contract. Do not edit them. Keep every stub signature.
- Each task edits only the files it lists. No new source files beyond those.
- Shader source lives in a Swift string and is compiled with `makeLibrary(source:)`. No `.metal` files.
- Structs shared between Swift and the shader use only `Float` and `SIMD4<Float>` fields.
- The audio callback copies samples and returns. No allocation, no analysis, no logging there.
- The tap must not mute playback.
- No commits. The user has not asked for any.
- Models and effort per task are part of the plan: budget is limited.

## Review Focus

1. **Permission missing or nothing playing** (all-zero audio): the app shows the ember and keeps running; `--probe` names both causes and the settings path. Owner: Task 2.
2. **Output device changes mid-performance** (headphones, AirPods), possibly at a new sample rate: capture resumes within a second or two and the analysis stays correct. Owners: Task 2 (rebuild), Task 1 (selftest case 6).
3. **Very quiet or very loud output**: the response is the same; silence and hiss are not amplified into a show. Owner: Task 1 (selftest cases 1 and 3).
4. **A long stall** (window drag, sleep and wake): no blow-up, no NaN, no burst of catch-up work. Owners: Task 1 (selftest case 7), Task 4 (dt clamp; 4K snapshot).
5. **Different screens**: 120 Hz, 5K, ultrawide, a 1080p projector, and resizing: motion is frame-rate independent, line width scales with height, textures are rebuilt on resize. Owner: Task 4 (snapshots at two sizes), Task 3 (frame rate from the screen).

---

### Task 0: Contract and scaffold (done)

**Files:** `Sources/Features.swift`, `Sources/main.swift`, stubs for every other source file, `build.sh`, `Info.plist`.

- [x] `./build.sh` succeeds in the sandbox and signs the bundle.

### Task 1: Senses. Model: sonnet, effort medium

**Files:**
- Replace: `Sources/Analyzer.swift`, `Sources/Synth.swift`

**Interfaces:**
- Consumes: `Features` (`Sources/Features.swift`).
- Produces: `Analyzer.push(_:sampleRate:)`, `Analyzer.advance(dt:) -> Features`, `runSelfTest() -> Bool`, `Synth.sampleRate`, `Synth.render(count:) -> [Float]`.

- [x] **Step 1: `Synth`.** Deterministic mono at 48 kHz, peak at most 0.5. Sections in seconds: 0-4 silence; 4-12 an A minor pad (A3, C4, E4, a little detune, 2 s fade-in); 12-24 the pad plus a kick every 0.5 s starting exactly at 12.0 (sine sweep 110 to 45 Hz, 180 ms decay), a hat on each off-beat (5-10 kHz noise burst, 40 ms), and a bass note; 24-28 the same groove with the pad moved to F sharp major; 28-32 white noise, no pad, no kick; 32 on, silence.
- [x] **Step 2: `runSelfTest`,** written first, as assertions that print one line each and return false on any failure. Feed in 512-sample pushes with `advance(dt: 512/rate)` unless stated.
  1. 3 s of zeros: `presence < 0.05`, `level < 0.05`, no `kickHit`.
  2. 4 s of a 440 Hz sine at -20 dBFS: `presence > 0.8`, `order > 0.8`, `clarity > 0.8`, `hue` within 0.03 of 0.25.
  3. A fresh analyzer, 4 s of the same sine at -40 dBFS: `level > 0.3`.
  4. A fresh analyzer, 3 s of white noise at -20 dBFS: `order < 0.25`, `clarity < 0.3`.
  5. A fresh analyzer fed `Synth` from 0 to 22 s: frames with `kickHit > 0` between 14 s and 22 s number 14 to 18.
  6. Continue case 2's analyzer with 2 s of the sine at 44.1 kHz: `hue` still within 0.03 of 0.25.
  7. A fresh analyzer: push 10 s of noise, then one `advance(dt: 10)`: all fields finite, and it returns in under 50 ms.
  8. Continue case 5 to 28 s: the circular distance between mean `hue` over 8-12 s and over 26-28 s exceeds 0.15.
- [x] **Step 3: `Analyzer`,** as specified under "The senses" in the spec. Ring buffer under an `os_unfair_lock`; FFT with vDSP.
- [x] **Step 4: Verify.** Run `./build.sh && build/Lightdancer.app/Contents/MacOS/Lightdancer --selftest; echo $?`. Expected: eight passing lines and `0`.

### Task 2: Tap. Model: opus, effort medium

**Files:**
- Replace: `Sources/SystemAudioTap.swift`

**Interfaces:**
- Produces: `SystemAudioTap.init(onSamples: @escaping (UnsafeBufferPointer<Float>, Double) -> Void)`, `start() throws`, `stop()`, `runProbe() -> Never`.

- [x] **Step 1: Read the sources of truth,** not memory: `AudioHardwareTapping.h`, `CATapDescription.h`, and the aggregate-device and tap keys in `AudioHardware.h` (all under the SDK's `CoreAudio.framework/Headers`), and Apple's article "Capturing system audio with Core Audio taps".
- [x] **Step 2: `start()`.** A global stereo tap of every process, unmuted, private. A private aggregate device containing the tap. Read the tap's stream format from the tap; do not assume it. An IO block that mixes to mono into a preallocated buffer (handle interleaved and non-interleaved layouts) and calls `onSamples(mono, sampleRate)`. Every failing call throws an error that names the call and its `OSStatus`.
- [x] **Step 3: `stop()`** tears everything down in reverse order and is safe to call twice. Call it when the app terminates.
- [x] **Step 4: Follow the output.** When the default output device changes, stop and start again on a non-audio queue.
- [x] **Step 5: `runProbe()`.** Start the tap, measure for up to 15 s, stop early once signal is heard. Print to stdout and show an `NSAlert` with either the format and peak level in dBFS, or, for all zeros: "Nothing is playing, or permission is missing" with the path System Settings > Privacy & Security > Screen & System Audio Recording. Exit 0 if signal was heard, 1 otherwise.
- [x] **Step 6: Verify.** `./build.sh` succeeds with no warnings in this file. Do not run the probe. Report every API fact you could not confirm from a header or Apple's documentation.

### Task 3: Shell. Model: sonnet, effort low

**Files:**
- Replace: `Sources/App.swift`
- Create: `README.md`

**Interfaces:**
- Consumes: `Renderer(view: MTKView)` (failable), `renderer.source`, `renderer.debug`.
- Produces: `runApp(source:display:windowed:didLaunch:) -> Never`.

- [x] **Step 1: `runApp`.** `NSApplication` with the regular activation policy and a minimal menu so Cmd-Q works. One window on `NSScreen.screens[display]` (default `NSScreen.main`), black, with an `MTKView` as its content. Windowed: 1280x720, titled, resizable, centred. Otherwise the same window sent to native fullscreen after it is shown. `preferredFramesPerSecond` from the screen's `maximumFramesPerSecond`. If `Renderer(view:)` returns nil, show an alert and exit 1. Call `didLaunch()` once the window is up. Print the list of displays with their indexes at launch.
- [x] **Step 2: Behaviour.** Esc or Q quits, F toggles fullscreen, D toggles `renderer.debug`. Hide the cursor until the mouse moves, re-armed every 3 s. Keep the display awake with `ProcessInfo.beginActivity`. Quit when the window closes.
- [x] **Step 3: `README.md`,** under 60 lines: what it is, build, first run (`open build/Lightdancer.app --args --probe`, then `open build/Lightdancer.app`), flags, keys, troubleshooting for the permission.
- [x] **Step 4: Verify.** `./build.sh` succeeds with no warnings in this file. Do not launch the app.

### Task 4: Light. Model: sonnet, effort high

**Files:**
- Replace: `Sources/Renderer.swift`, `Sources/Shaders.swift` (create)

**Interfaces:**
- Consumes: `Features`, including `Features.scripted(at:)` through `--snapshot DIR --scripted`.
- Produces: `Renderer.init?(view: MTKView)`, `var source: (Double) -> Features`, `var debug: Bool`, `runSnapshot(dir:width:height:times:source:) -> Bool`.

- [x] **Step 1: Pipeline.** One frame function used by both the view and the offscreen path: field substeps (ping-pong float texture), light with afterglow (ping-pong HDR texture with mips), present to the target. Textures are rebuilt when the size changes. Everything in "The body" and "The light" of the spec.
- [x] **Step 2: `runSnapshot`.** Step from t = 0 at 60 frames per second, write `tNNN.NN.png` at each requested time, and print per frame `t=… mean=… centre=… corner=…` (mean luminance 0-1 of the whole frame, of the central 10%, and of the four corner 10% squares).
- [x] **Step 3: Calibrate against the full chain** (`--scripted` isolates the renderer from the analysis). Run outside the sandbox: `build/Lightdancer.app/Contents/MacOS/Lightdancer --snapshot <dir>`, then look at the PNGs. Numbers revised after the first direction round. Acceptance at 1280x720:
  - t=2: `mean < 0.02`, and `centre` at least 4 times `corner`. The ember is visible.
  - t=9: `mean` between 0.008 and 0.25, `corner < 0.004`. Fine luminous threads form arcs or spirals inside an irregular body; darkness surrounds it.
  - Across one beat (t=16.0 to 16.5 in steps of 0.05): `mean` swings by less than 0.02 of full scale. At t=16.1 a thin ring is visible leaving the centre.
  - With `LD_AGE=1` (warmed up) the same holds, gaps between threads stay near-black, and `clip < 0.005`.
  - t=26: a clearly different hue from t=9. No frame shows more than a few neighbouring palette hues.
  - t=31.5: visibly more tangled than t=9.
  - t=36: `mean` at most half of t=31.5.
  - No large area clipped to white in any frame.
- [x] **Step 4: Sizes and stalls.** `--size 3840x1600 --at 9,16` still passes the t=9 numbers and line weight looks the same relative to the frame. A frame with `dt` of 1 s leaves every pixel finite.
- [x] **Step 5: Meters.** `debug` draws the twelve features as small bars in the lower left.

### Task 5: Integration and direction. Model: the session model

- [x] Copy each task's files into the project. `./build.sh`. `--selftest` exits 0.
- [x] `--snapshot` with the real chain (no `--scripted`), outside the sandbox. Look at every frame; send direction notes to the Light agent until the frames match the spec's statement.
- [x] Read `SystemAudioTap.swift` once, and check every aggregate-device and tap key it uses against `AudioHardware.h`.
- [x] A 3 s windowed smoke run with `--synthetic` to prove the app launches and draws without crashing.
- [x] Report what was verified and what needs the user: the permission click and live music.
