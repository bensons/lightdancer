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
- `--windowed`    1280x720 window instead of fullscreen
- `--display N`   screen to perform on (0 = main); a bad number falls back to main
- `--probe`       check that system audio can be captured, report, and quit
- `--selftest`    run the audio-analysis self-check
- `--snapshot DIR`  render stills as PNGs (`--scripted`, `--size WxH`, `--at s,s,...`)

## Keys

- Esc or Q: quit
- F: toggle fullscreen
- D: show or hide the feature meters

## Permission trouble

Lightdancer needs permission to record system audio. Grant it under
System Settings > Privacy & Security > Screen & System Audio Recording.
If the screen stays dark while music plays, run `--probe`, check that
permission, then relaunch. `--synthetic` works without any permission.

If `--probe` says the capture device delivered no audio at all, add
`--tap-with-output` to both commands. It is a second way of wiring the capture.
