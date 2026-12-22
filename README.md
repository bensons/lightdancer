# Lightdancer

Lightdancer listens to whatever your Mac is playing and answers in light:
a fullscreen performance of color and motion that follows the music.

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
`open build/Lightdancer.app --args --windowed`.

## Flags

- `--synthetic`   built-in test music; silent, needs no permission
- `--mind`        a Claude Code session instead of music; `./mind-tap.sh` starts it (see Mind mode)
- `--windowed`    1280x720 window instead of fullscreen
- `--display N`   screen to perform on (0 = main); a bad number falls back to main
- `--dance NAME`  which dance: `threads` (default) or `film`; a bad name falls back to threads
- `--probe`       check that system audio can be captured, report, and quit
- `--selftest`    run the self-checks: audio analysis, then mind mode
- `--snapshot DIR`  render stills as PNGs (`--scripted` or `--mind`, `--dance NAME`, `--size WxH`, `--at s,s,...`);
  with `--mind --stdin` the stills are of events piped in, as in `./mind-tap.sh --replay FILE -- --snapshot DIR --stdin`

## Keys

- Esc or Q: quit
- F: toggle fullscreen
- D: show or hide the feature meters
- Space: switch between the two dances

## Dances

- `threads`: one body of glowing threads on black.
- `film`: the same body seen as if shot on film through an old wide lens. The picture is a
  letterboxed strip with scan lines; light leaves the threads sideways as streaks in the opposite
  colour and drains to both edges; a kick sends out two upright bars instead of a ring.

## Mind mode

With `--mind` the light answers a Claude Code session at work instead of music. A tool call leaving
is the kick and its result coming back is the snare. Time spent without committing to anything is
turbulence, and it settles into arcs when something is done. Failed results roughen the body.

    ./mind-tap.sh                  follow the most recently active session on this Mac
    ./mind-tap.sh --replay FILE    perform a finished session; waits over 20 s are shortened
    ./mind-tap.sh --check          check the transcript filter against a built-in sample

Claude Code's transcript format is internal and changes between versions. After an update, run
`./mind-tap.sh --check FILE` on a recent session: a line the filter cannot read is skipped, and the
check shows whether its counts still agree with the file.

Flags for the app go after `--`, for example `./mind-tap.sh -- --windowed --dance film`.
Session files are the `.jsonl` files in the folders under `~/.claude/projects`.

- The colour is the kind of work: speaking to you is amber, writing rose, running commands violet,
  searching sky blue, reading mint. Mixed work, or a long thought, pales it.
- It reads timing and structure only: when a step lands, what kind it is, how much came back and
  whether it failed. No text, tool input, tool name or path leaves the script.
  `./mind-tap.sh --check FILE` tests that on any session file.
- It is not a view into the model's thoughts. The script reads no reasoning text, and the Claude Code
  version this was built against does not write any to the transcript.
- The light runs a little behind the work: Claude Code writes a response's records when the response
  ends, so the kick lands as a tool call starts, not while it is being composed.
- It needs no audio permission. On macOS 14 install `jq` first (`brew install jq`); macOS 15 and
  later ship it.
- If you start a new session, restart the script: it keeps following the file it began with.

## Permission trouble

Lightdancer needs permission to record system audio. Grant it under
System Settings > Privacy & Security > Screen & System Audio Recording.
If the screen stays dark while music plays, run `--probe`, check that
permission, then relaunch. `--synthetic` works without any permission.

If `--probe` says the capture device delivered no audio at all, add
`--tap-with-output` to both commands. It is a second way of wiring the capture.
