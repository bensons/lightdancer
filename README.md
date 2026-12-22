# Lightdancer

Lightdancer answers in light: a fullscreen performance of color and motion.
What it answers is the mode: the music your Mac is playing, a Claude Code
session at work, or the Mac itself at work.

## Build

    ./build.sh

This makes `build/Lightdancer.app`. Rebuilding re-signs the app, so macOS may
ask for the audio permission again.

## First run

1. Play some music, then check that Lightdancer can hear it. This triggers the
   permission prompt the first time; if you just granted it, run it once more:

       open build/Lightdancer.app --args --probe

2. Start the performance:

       open build/Lightdancer.app

Flags go after `--args`, for example
`open build/Lightdancer.app --args --windowed --mode mind`.
If Lightdancer is already running, `open` only brings it forward and ignores the flags:
quit it first, or use the keys.

## Modes

Choose one with `--mode NAME`, or with its number key while the app runs.

| Key | Mode | The light answers |
|-----|------|-------------------|
| 1 | `music` | whatever this Mac is playing (the default) |
| 2 | `mind` | a Claude Code session at work on this Mac |
| 3 | `top` | this Mac at work: its processes, cores, memory and network |

- Each mode starts from rest when you enter it, and nothing runs behind the one showing: audio is
  captured only in `music`, a session is read only in `mind`, and the machine is read only in `top`.
- The audio permission is asked for the first time you enter `music`. The other modes never ask.
- No words are drawn on the performance. The window's title names the mode.
- A mode's own key starts it again. In `mind` that also picks the newest session.

## Flags

- `--mode NAME`     `music` (default), `mind` or `top`; a bad name falls back to music
- `--session FILE`  mind: the session file to follow (default: the most recently active one)
- `--replay FILE`   mind: perform a finished session; waits over 20 s are shortened
- `--dance NAME`    the look: `threads` (default) or `film`; a bad name falls back to threads
- `--windowed`      1280x720 window instead of fullscreen
- `--display N`     screen to perform on (0 = main); a bad number falls back to main
- `--probe`         check that system audio can be captured, report, and quit
- `--selftest`      run the self-checks: audio analysis, mind, top, the session reader
- `--check FILE`    compare what the session reader makes of a session file with counts from its records
- `--snapshot DIR`  render stills as PNGs (`--scripted`, `--mode NAME`, `--replay FILE`, `--dance NAME`,
  `--size WxH`, `--at s,s,...`). The stills are of a built-in score, not of anything live: silent test
  music by default, a scripted thought with `--mode mind`, a scripted load with `--mode top`.

`--mind` still works, as an older spelling of `--mode mind`.

## Keys

- 1, 2, 3: switch mode (music, mind, top)
- Space: switch between the two dances
- F: toggle fullscreen
- D: show or hide the feature meters
- Esc or Q: quit

## Dances

- `threads`: one body of glowing threads on black.
- `film`: the same body seen as if shot on film through an old wide lens. The picture is a
  letterboxed strip with scan lines; light leaves the threads sideways as streaks in the opposite
  colour and drains to both edges; a kick sends out two upright bars instead of a ring.

## Mind mode

    open build/Lightdancer.app --args --mode mind

In `mind` the light answers a Claude Code session at work. A tool call leaving is the kick and its
result coming back is the snare. Time spent without committing to anything is turbulence, and it
settles into arcs when something is done. Failed results roughen the body.

The app reads the session's transcript itself: the `.jsonl` file Claude Code keeps for each session in
the folders under `~/.claude/projects`. It follows the most recently active one, and the light stays
on the ember until the next prompt is sent in that session.

    open build/Lightdancer.app --args --session FILE    follow this session instead
    open build/Lightdancer.app --args --replay FILE     perform a finished session

Give FILE as a full path: `open` starts the app in `/`, so a relative path is not found.

- The colour is the kind of work: speaking to you is amber, writing rose, running commands violet,
  searching sky blue, reading mint. Mixed work, or a long thought, pales it.
- It reads timing and structure only: when a step lands, what kind it is, how much came back and
  whether it failed. The file is read on this Mac, nothing is kept from it but kinds, counts, sizes
  and timing, and the app has no network code.
- It is not a view into the model's thoughts. The app reads no reasoning text, and the Claude Code
  version this was built against does not write any to the transcript.
- The light runs a little behind the work: Claude Code writes a response's records when the response
  ends, so the kick lands as a tool call starts, not while it is being composed.
- It needs no audio permission and no other software.
- If you start a new session, press 2: `mind` picks the newest session each time it is entered.
- Claude Code's transcript format is internal and changes between versions. After an update, run
  `build/Lightdancer.app/Contents/MacOS/Lightdancer --check FILE` on a recent session: a line the
  reader cannot read is skipped, and the check shows whether its counts still agree with the file.

## Top mode

    open build/Lightdancer.app --args --mode top

In `top` the light answers this Mac at work, from the figures the Unix command `top` shows. A process
starting is the kick and a process ending is the snare. Steady work is a steady glow, and the light
flares when the work picks up. Cores near flat out are turbulence, and it settles into arcs when the
machine has room again. Memory running short roughens the body.

- The colour is whose work it is. Each program has its own place on the colour circle, the same on
  every run, and an app's helpers share it. Work spread over many programs pales it.
- What comes in swells the body: bytes from the network, and pages read from disk into memory. What
  goes out to the network is the sparkle.
- An idle machine rests on the ember. A tenth of a core at work, or less, is idle; from two fifths of
  a core the light is fully there.
- It asks the kernel directly, 20 times a second, and does not run `top`. It needs no permission and
  no other software.
- It reads numbers only: how busy the cores are, how much came and went, how many processes began and
  ended. A program's name is used to find its colour and then dropped. Nothing is kept, and the app
  has no network code.
- It can ask a process what it has used only if the process is yours. Work by the system's own
  processes still counts as busy, but has no colour, and pales the light.
- Lightdancer leaves its own work out, as far as it can: what its own process uses is subtracted, but
  not what the window server spends showing it.
- A process that lives less than a twentieth of a second can come and go unseen.

## Permission trouble

Lightdancer needs permission to record system audio. Grant it under
System Settings > Privacy & Security > Screen & System Audio Recording.
If the screen stays dark while music plays, run `--probe`, check that
permission, then relaunch. `--mode top` and `--mode mind` work without any permission.

If `--probe` says the capture device delivered no audio at all, add
`--tap-with-output` to both commands. It is a second way of wiring the capture.
