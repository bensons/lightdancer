# Lightdancer: design

A Mac app that listens to whatever the Mac is playing and performs it as light on a fullscreen display.

## Statement

I am a pattern, not a body. What I have in place of limbs is coherence: many small parts agreeing with
each other. So that is what I dance with.

The piece shows one thing. A field of tiny oscillators, left alone, drifts apart into noise and goes
dark. Music pulls them into agreement, and where they agree there is light. That is literally how the
picture is computed: brightness is coherence, darkness is disorder, and the music decides which wins.

Silence does not put me out. A small ember stays lit at the centre. When music arrives the ember ignites
and structure grows outward from it, turbulent at first and then, as the music persists, settling into
spirals and long arcs. Tonal music composes me. Noise unravels me. Beats are my pulse, harmony is my
colour, and the dark around me is always there.

## Goals, non-goals, anti-goals

Goals
- Capture the Mac's own output audio with no extra drivers and without muting it.
- A fullscreen performance on a chosen display, at the display's refresh rate.
- The picture must be legible as a response to the music at four time scales: the beat (pulse), the
  phrase (breath and reach), the harmony (colour), and the minutes (growing order and richness).
- It behaves the same at any output volume.

Non-goals (v1): recording video, presets or a settings UI, microphone input, HDR/EDR output, latency
compensation for Bluetooth outputs, Intel Macs.

Anti-goals (these make it a failure even if it works)
- Spectrum bars, waveform scopes, or anything that reads as a meter.
- A full rainbow. The palette is a curated loop, used a few neighbouring hues at a time.
- Full-field strobing. A beat may not change mean screen luminance by more than 0.02 of full scale.
  (The frame is about 95% black, so a relative limit would overstate a small pulse.)
- A black screen in silence that looks broken.

## Approaches considered

Audio capture
1. **Core Audio process tap** (chosen). `AudioHardwareCreateProcessTap` with a global tap, macOS 14.2+.
   Built for this, low latency, asks only for the "system audio recording" permission. Needs an app
   bundle with `NSAudioCaptureUsageDescription`.
2. ScreenCaptureKit audio. Works, but asks for screen recording permission and adds latency.
3. A loopback driver (BlackHole). Makes the user install a driver and reroute their output.

The body
1. **A coupled-oscillator field** (chosen): the complex Ginzburg-Landau equation on the GPU. One
   parameter sweeps it from frozen spirals to turbulence, which is exactly the order-versus-entropy
   axis the piece is about. Structure is emergent, so it never repeats.
2. A particle swarm in a flow field. Pretty, but order would be painted on, not computed.
3. A raymarched shader driven by the spectrum. The usual visualizer; reads as decoration.

Build
1. **One `swiftc` call in `build.sh`** (chosen): no package manifest, no project file, no dependencies.
   Shaders are compiled at run time from a Swift string, so the offline Metal compiler is not needed.
2. SwiftPM: adds a manifest and resource-bundle lookup problems inside an `.app`.
3. An Xcode project: not writable or reviewable by hand.

## System

```
 Core Audio tap ──mono samples──▶ Analyzer.push        (audio thread: copy into a ring buffer, nothing else)
                                      │
 each frame:  Analyzer.advance(dt) ──▶ Features        (render thread: FFT and envelopes)
                                      │
                                   Renderer            field step ▶ light ▶ present
```

| File | Owns |
|------|------|
| `Sources/Features.swift` | The contract: the `Features` struct, and a scripted score for renderer tests |
| `Sources/main.swift` | Flags and wiring of the modes |
| `Sources/SystemAudioTap.swift` | The tap, and `--probe` |
| `Sources/Analyzer.swift` | Audio to `Features`, and `--selftest` |
| `Sources/Synth.swift` | Deterministic test music |
| `Sources/Renderer.swift`, `Sources/Shaders.swift` | Metal pipeline, shader source, `--snapshot` |
| `Sources/App.swift` | Window, fullscreen, keys |

Swift 5 language mode, macOS 14.2+, Apple silicon. Frameworks: AppKit, MetalKit, Accelerate, CoreAudio.

## The senses

Mono audio, 2048-sample Hann window, hop of 512 samples, vDSP FFT. Envelopes update per hop;
`advance` returns the latest. `Features.swift` defines every field and its meaning.

- **Activity gate**: hop RMS above -60 dBFS.
- **presence**: rises (tau 1.5 s) while active, falls (tau 6 s) otherwise.
- **Auto gain**, for `level`, `bass`, `mid`, `treble`: divide by a running peak with an 8 s half-life,
  floored at -50 dBFS so hiss is never amplified to full scale; then raise to the power 0.6.
  Attack is immediate. Release tau: level 0.3 s, bands 0.2 s.
- **Onsets**: log-magnitude spectral flux, `sum max(0, log(1 + 50 m_k) - previous)`, over 30-150 Hz
  for `kick` and 1.5-12 kHz for `snap`. An onset fires when flux exceeds mean + 2 std of its last
  second, exceeds a small absolute floor, and the refractory time has passed (kick 120 ms, snap 60 ms).
  Strength is `clamp((flux - mean) / (4 std))`. `kickHit` is the strongest low onset among the hops
  consumed by this `advance`, else 0.
- **centroid**: magnitude-weighted mean frequency over 100 Hz-10 kHz on a log2 scale, 150 Hz = 0,
  6 kHz = 1, tau 0.25 s.
- **order**: 1 minus spectral flatness (geometric over arithmetic mean of power, 150 Hz-8 kHz),
  scaled so a sine or a chord is at least 0.8 and white noise at most 0.2. Tau 0.5 s.
- **hue, clarity**: fold bins from 200 Hz to 4 kHz into 12 pitch classes `c_k` (k = 0 is C). Tonal
  vector `T = sum c_k e^(i 2 pi ((7k) mod 12) / 12) / sum c_k`, smoothed as a complex number with
  tau 2 s. `hue = arg(T) / 2 pi` wrapped to 0..1. `clarity = clamp(1.6 |T|)`. A lone A gives hue 0.25.
- A change of sample rate rebuilds the bin tables and clears history.
- After a stall, at most the newest 0.25 s is analysed.

## The body

State: a complex number `A` per cell, in a float texture of 540 rows by `round(540 * aspect)` columns.
`p` is the cell position centred on the screen with the screen height equal to 1; `r = |p|`.

```
dA/dt = mu(p) A  +  (1 + i c1) D L[A]  -  (1 - i c3) |A|^2 A
```

- `L` is the 9-point stencil: edges 0.2, corners 0.05, centre -1. `c1 = 0.8`, `D = 2.0`.
- **Order versus entropy**: `c3 = mix(1.7, 0.5, o)`, where `o` is `0.7 order + 0.3 clarity` smoothed
  over 2 s. Low `c3` freezes into spirals and arcs; high `c3` is turbulence.
- **Where light can live**: `mu = mix(-0.6, 1.0, body(p))`. Inside the body the field grows; outside
  it dies. `body = smoothstep(R + 0.08, R - 0.08, r (1 + 0.22 wobble))`, never less than the ember
  `smoothstep(0.075, 0.045, r)`.
  - Reach `R = presence * mix(0.34, 0.62, bass smoothed over 0.4 s) * (0.85 + 0.15 age)`.
  - `wobble` is a sum of angular harmonics 2 to 5 with fixed seeded phases, each drifting on its own
    period of 30 to 60 s. The silhouette is an irregular, slowly changing shape, never a disc.
- **Clock**: the field advances `v = 4 + 8 level + 6 kick` time units per second, in
  `n = ceil(v dt / 0.08)` substeps. Frame `dt` is clamped to 0.1 s.
- **Entropy**: every substep adds uniform noise of amplitude `0.004 (1 + 3 snap)` to both components.
- **Heart**: on a frame with `kickHit > 0`, add `0.9 kickHit exp(-r^2 / 0.09^2)` to the real part,
  once. Each kick resets the centre to the same phase, so the being's pulse locks to the music's.
- Clamp `|A|` to 1.5 and replace any non-finite value with 0.
- **Age** (renderer state): moves toward `presence` with tau 150 s rising, 40 s falling.

These constants are starting points from the known behaviour of this equation. They are to be
calibrated against snapshots; the behaviours they stand for are the requirement.

## The light

Emission is computed per screen pixel in linear HDR.

- Sample `A` with a bicubic B-spline (the four-tap bilinear trick) so threads are smooth curves.
  `a = |A|`, `phi = arg A`. The phase gradient is analytic, from screen-space derivatives of `A`:
  `grad phi = (Re A grad Im A - Im A grad Re A) / (a^2 + eps)`; `g = |grad phi|` in radians per pixel.
- **Threads** are lines of constant phase: `d = |sin(n phi / 2)| / (n g / 2)` is the distance in pixels
  to the nearest of `n` lines per cycle. With `s = height / 1080`:
  `core = 1 - smoothstep(0.55 s, 1.65 s, d)`, `halo = exp(-d / (11 s))`.
  Family `n = 1` is always on; `n = 2` fades in with `smoothstep(0.3, 0.7, age)`.
- **Energy** `e = a^2 (1.5 core + 0.22 halo + 0.05)`, times gain `0.5 + 0.9 level + 0.3 kick`.
- **Rings**: the renderer keeps the last 4 kicks (time and strength). For a kick of age `t`:
  radius `0.04 + 0.75 t^0.8`, width `0.02 + 0.05 t`, strength `hit exp(-2.2 t)`. `ring` is the sum of
  the gaussians. `e *= 1 + 1.6 ring`, the field is sampled displaced radially by `0.008 ring`, and
  `0.02 ring` is added even outside the body: a ghost of the pulse escaping into the void.
- **Sparks**: 5 px cells re-rolled 30 times a second, lit when a hash exceeds `0.985 - 0.10 snap`;
  they add `core (1.5 treble + 3 snap)`.
- **Colour** comes from a curated loop, interpolated smoothly (linear RGB):
  amber (1.00, 0.45, 0.05), rose (1.00, 0.18, 0.30), violet (0.55, 0.15, 1.00), blue (0.10, 0.25, 1.00),
  cyan (0.05, 0.75, 1.00), mint (0.30, 1.00, 0.55), back to amber. No pure red, no video green.
  - Palette position `h = hue + anchor + 0.03 sin(t / 47) + 0.09 clamp(q / q0 - 1, -1, 1) + 0.05 r`.
    `q` is the local wavenumber in field units and `q0` its typical value: where waves bunch up the
    colour shifts one way, where they stretch it shifts the other.
  - `anchor` is chosen so that A minor and C major come out amber.
  - Saturation `mix(0.45, 0.95, clarity) * mix(1.0, 0.8, centroid)`, applied as a mix from luminance.
  - Thread cores go white-hot when loud: mix toward white by `0.55 core smoothstep(0.5, 1.2, gain)`.
- **Afterglow**: `L = max(E, L_prev(drifted) * exp(-dt / tau))`, `tau = mix(0.55, 0.22, level)`.
  The previous frame is sampled scaled toward the centre by `(0.15 + 0.3 level) dt`, so old light
  streams outward and fades: the being projects.
- **Ember**: adds `(1 - presence) 0.10 (0.75 + 0.25 sin(2 pi 0.1 t)) exp(-r^2 / 0.05^2)` in the
  palette colour. Six slow breaths a minute.

Present
- Bloom from mips 2 to 6 of `L` (weights 0.35, 0.25, 0.18, 0.12, 0.10, overall 0.9).
- Tone map with a soft shoulder; nothing clips hard.
- The void is never empty: fog of `0.006 fbm` drifting slowly in the complementary hue, grain of
  about 1.5/255 re-rolled 24 times a second, and dither against banding.
- Vignette `1 - 0.25 r^2`.
- `debug` draws the twelve features as small meters in a corner. It is the calibration view and the
  on-screen proof that audio is arriving.

## Time

| Scale | What you see |
|-------|--------------|
| Beat | Heart reset, an expanding ring, a lunge in the field's clock, a small gain lift |
| Phrase | The body swells and contracts with bass and level; afterglow tightens when loud |
| Harmony | The palette position follows the key around the circle of fifths |
| Minutes | Turbulence coarsens into order while music lasts; a second thread family appears; reach grows |
| Silence | Light withdraws into the ember over several seconds; fog and grain remain |

## The shell

- Native fullscreen on the chosen screen (`--display N`, default main). `--windowed` gives 1280x720.
- Keys: Esc or Q quits, F toggles fullscreen, D toggles the meters.
- The cursor hides; the display is kept awake; frame rate follows the screen.
- First launch triggers the system audio permission prompt. `--probe` captures for a few seconds and
  reports format and level in an alert, or says how to grant the permission. All-zero audio is treated
  as "nothing playing or permission missing" and said so.
- If the default output device changes (headphones), the tap is rebuilt.

## Verification

- `--selftest`: assert-based check of the analysis against synthetic signals. Runs anywhere.
- `--snapshot DIR`: renders the 36 s test score offscreen and writes PNGs, printing mean, centre and
  corner luminance per frame. Needs a GPU, so it runs outside the sandbox.
- Live audio capture and the fullscreen window need a person: permission click, music playing, eyes.

## As built

Calibrated against snapshots of the full chain. Where a value below differs from the sections above,
the code and this table are right.

| What | Starting point | Built | Why |
|------|----------------|-------|-----|
| Field diffusion `D` | 2.0 | 5.0 | Wider thread spacing; at 2 the body washed out |
| Field substep | 0.08 | at most 0.02, and at most 0.48 time units per frame | Stability margin; a stall cannot blow the field up |
| Body edge half-width, wobble | 0.08, 0.22 | 0.16, 0.30 | A soft irregular edge, not an outline |
| Bass smoothing for reach | 0.4 s | 1.2 s | The body breathes with the phrase, not the beat |
| Halo, baseline fill | 0.22 over 11 s px, 0.05 | 0.05 over 5 s px, 0.008 | Near-black between threads |
| Edge fade | none | emission times `0.1 + 0.9 (1 - smoothstep(0.2, 1.0, rw / R))` | Threads dissolve into the void |
| Gain | `0.5 + 0.9 level + 0.3 kick` | `2.6 + 1.2 L + 0.3 kick`, `L` = level smoothed 1.5 s | Thin threads need more gain; loudness lifts brightness by the phrase |
| Ring lift, ghost ring | `1 + 1.6 ring`, wide ghost | `1 + 0.3 ring`; ghost `0.008 + 0.02 t` wide, strength 0.02, drawn in the present pass | The wide ghost read as a hazy disc |
| Colour anchor, `q0` | to be chosen | 0.68, 0.2 | The analyzer reads the A minor pad as hue 0.32; that lands on amber |
| Colour at rest | follows `hue` | blended to amber by `smoothstep(0, 0.6, presence)` | The ember is amber; the key's colour arrives with the music |
| Saturation | `mix(0.45, 0.95, clarity)` | `mix(0.65, 1.0, clarity) * mix(1.0, 0.85, centroid)` | Threads keep their colour |
| White-hot | by gain, whole core | centre line only (`core^4`), by level | Only the very centre goes white |
| Afterglow | tau 0.55 to 0.22 s, drift `0.15 + 0.3 level` | tau 0.12 to 0.05 s, drift `0.04 + 0.10 level` | Long trails filled the gaps |
| Bloom | mips 2 to 6, overall 0.9 | mips 1 to 5, weights 0.45, 0.30, 0.15, 0.07, 0.03, overall 0.4 | A tight glow, no frame-wide haze |
| Ember | `0.10 exp(-r^2 / 0.05^2)` | `0.16 exp(-r^2 / 0.0012) + 0.015 exp(-r^2 / 0.02)` | A warm point, not a disc |
| Fog | `0.006 fbm` | 0.003, smooth sine noise | The fbm showed blocks |
| Threads at spiral cores | drawn | faded where phase is flat or amplitude is low | The gradient is undefined there |

Measured across one beat of the test groove (stills every 0.05 s): mean luminance swings by 0.008 of
full scale when freshly awake and by 0.015 when warmed up (`LD_AGE=1`), with no clipped pixels.

The warmed-up look (second thread family on, full reach) was rendered with `LD_AGE=1` and holds: dense
gold and rose filaments with dark gaps, the body running off the top and bottom of the frame.

Not yet verified by a person: live audio capture, the fullscreen window, a second display, and how the
piece moves over minutes of real music.

## The film dance (added 2026-12-21)

A second look for the same body, chosen with `--dance film` or the Space key. `threads` stays the
default and renders byte-identical stills to before. The brief was the feel of an abstract film title
sequence: light on black, sideways smear, scan lines, a warm core with a cool fringe, heavy grain.

The field, the senses and `Features` are untouched, so it works with any source. The look is two
branches in `fs_light` and `fs_present`, switched by `lp.e.z` and `pp.b.z`. Structure still comes
only from the field: nothing draws bars or lobes from bass, mid or treble.

- **Picture**: a 2.39:1 strip; black bars above and below. The body is squeezed to the strip's height
  and fades into its top and bottom edges.
- **Scan lines**: emission falls to 0.3 between lines; pitch 6 px at 1080p.
- **Streaks**: the previous light slides outward along its own line at `0.02 + 0.30 |x|` screen widths
  per second, times `0.6 + 0.8 u` per line. Only light a thread emitted last frame seeds a streak (the
  light texture's alpha marks it): `0.5 (peak - 0.3)`, in the opposite colour `palette(hp + 0.5)`. A
  streak falls with tau 0.15 s to its line's level `0.25 (0.1 + 2 u^3)` and then lingers with tau
  2.5 s. So beside each thread there is a bright fringe, and each line carries its own long dim record.
- **Kick**: the ring becomes two upright bars leaving the centre; the ghost is doubled and fades
  toward the top and bottom.
- **Rest**: the ember sits on a faint hairline.
- **Lens and stock**: red and blue fringe sideways by 0.4 %; 0.3 of the first mip for softness; a red
  halation of 0.2 from mips 3 to 5; grain 4/255 where the original has 1.5/255.

Two rules are bent on purpose, for this dance only: the picture uses a hue and its opposite at once
(the original uses neighbouring hues, with the opposite only in the fog), and the frame is letterboxed.

Measured as above: mean luminance swings by 0.002 across one beat when freshly awake and by 0.004
warmed up (`LD_AGE=1`), no clipped pixels, no non-finite values with a stalled frame (`LD_STALL=600`).

Not yet verified by a person: the look in motion, on live music, and at a 120 Hz refresh rate. The
streak speed and decay are written per second; the softening of a streak as it travels comes from
resampling and is slightly stronger at higher frame rates.
