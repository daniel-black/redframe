# Reel

Reel is a screen recorder and editor for macOS, written in [Blood](https://blood-lang.org) with a
thin Objective-C layer for the macOS media APIs.

- Record a display, one window, or an area you drag out. Add system audio and the microphone if
  you want them.
- Reel draws the cursor itself: larger, smoothed, gliding between stops, with click ripples and
  motion blur.
- Zooms are made for you where you click and type. Every zoom stays editable on the timeline.
- Trim, cut, and speed up slow stretches (or let Reel find the quiet parts).
- Frame the video on a gradient background with padding, rounded corners and a shadow.
- Export MP4 (H.264 + AAC) or GIF.
- Take screenshots of a display, a window or an area, from Home or from anywhere with
  ⌥⇧3 (screen under the mouse), ⌥⇧4 (area) and ⌥⇧5 (front window). A small panel offers
  Copy, Edit and Show in Finder. A new still has no background, so Copy gives exactly what was
  on screen; add framing in the editor if you want it. Crop in the editor (drag the box's corners or
  edges, or drag a new box). Export as PNG or copy to the clipboard. "Save Frame" in the video editor saves the frame under the playhead the same way.

## Build and run

Needs macOS 15 or later on Apple Silicon and the Blood toolchain in `~/.blood/bin`.

```sh
export PATH="$HOME/.blood/bin:$PATH"
./scripts/bundle.sh          # builds build/Reel.app
open build/Reel.app
```

On the first recording, macOS asks for Screen Recording permission. Allow Reel in System
Settings > Privacy & Security > Screen & System Audio Recording, then quit and reopen Reel.

Each rebuild with an ad-hoc signature looks like a new app to macOS, so it asks again. To keep the
permission across rebuilds, create a local signing certificate once:

```sh
./scripts/make-dev-cert.sh   # adds a "Reel Dev" certificate to your login keychain
./scripts/bundle.sh          # now signs with it
```

For development, `blood build --dev -o build/reel-dev && ./build/reel-dev` runs without a bundle.
Permissions then belong to the terminal app that starts it.

## Use

1. Pick **Display**, **Window** or **Area**, set the audio and the countdown, and press
   **Start Recording**.
2. Press **⇧⌘2** (or **Stop** in the floating controls) to stop. The editor opens.
3. In the editor:
   - **Timeline:** drag the white handles to trim. Drag on the clip to cut a stretch. Drag on the
     zoom or speed track to add a region. Drag a region to move it, or its edges to resize it.
     Click a region to select it.
   - **Keys:** Space plays and pauses. ← and → step one frame (with ⇧, one second). Delete
     removes the selection. ⌘Z and ⇧⌘Z undo and redo. ⌘E exports.
   - **Inspector:** Look (background, padding, corners, shadow, canvas shape), Cursor, Camera
     (zoom scale and pace, automatic zoom), Audio, Export.
4. Exports go to `~/Movies/Reel/Exports`.

Recordings live in `~/Movies/Reel/<date and time>/`. Edits are saved beside each recording in
`project.json` and never change the recording.

### Command-line flags

| Flag | Effect |
| --- | --- |
| `--record SECONDS` | Records the main display at once, with no countdown, then opens the editor. |
| `--open DIR` | Opens the recording in `DIR`. |
| `--export` | Exports the opened recording with its saved settings. |
| `--play` | Starts playback when the editor opens. |

Set `REEL_LOG=1` to print export progress to stderr.

## How it works

Blood owns the logic: the project model, the source-to-output time mapping, cursor smoothing
and glide, automatic zooms and the camera path, idle detection, the per-frame render plan, and
all of the UI. The native layer (`native/`) captures with ScreenCaptureKit, samples the pointer,
draws frames with Core Image, plays the preview through AVFoundation, and writes the exports.

| Path | Contents |
| --- | --- |
| `main.blood` | The runner loop: windows, timers, the preview and thumbnail bindings. |
| `src/app.blood` | State, messages and the update function. |
| `src/home.blood`, `src/editor.blood`, `src/inspector.blood`, `src/tracks.blood`, `src/hud.blood` | Views. |
| `src/rec.blood`, `src/timeline.blood`, `src/cursor.blood`, `src/camera.blood`, `src/project.blood`, `src/plan.blood` | Core algorithms (unit tested). |
| `src/store.blood` | Library, recording and project files. |
| `native/capture.m` | Permissions, sources, recording, input sampling, area picker, hotkey. |
| `native/render.m` | Compositor, preview player, export, thumbnails. |

A recording folder holds `screen.mov` (HEVC, captured without the cursor), `events.tsv` (pointer,
click and key events), `cursors/` (the cursor shapes seen), `meta.json`, `project.json` and
`thumb.jpg`.

Run the tests with `blood test src/`.
