# Redframe

Redframe is a free, open-source screen recorder, editor and screenshot tool for macOS. It is
written in [Blood](https://github.com/anomalyco/blood), with a thin Objective-C layer for the
macOS media APIs. Your recordings and screenshots stay on your Mac.

## Install

Redframe needs macOS 15 or later on a Mac with Apple Silicon.

### Download

1. Download `Redframe-<version>.zip` from the
   [latest release](https://github.com/daniel-black/redframe/releases/latest).
2. Unzip it, and move **Redframe** to your **Applications** folder.
3. Open Redframe. macOS blocks it the first time, because Apple did not check it (that needs a
   paid Apple developer account). Click **Done**.
4. Open **System Settings > Privacy & Security**, scroll down, and click **Open Anyway** next
   to Redframe. Enter your password.

If you use Terminal, this command does steps 3 and 4:

```sh
xattr -dr com.apple.quarantine /Applications/Redframe.app
```

On the first recording or screenshot, macOS asks for Screen Recording permission. Turn on
Redframe in **System Settings > Privacy & Security > Screen & System Audio Recording**, then
quit and reopen Redframe.

**Updates:** Home shows a banner when a new version is out. Download it and replace the old app.
macOS asks you to do step 4 again for each new download, but your permissions stay.

### Build from source

You need the Xcode Command Line Tools (`xcode-select --install`) and
[Blood](https://github.com/anomalyco/blood) 0.0.23. An app you build yourself opens with no
warning.

```sh
git clone https://github.com/daniel-black/redframe.git
cd redframe
./scripts/bundle.sh
mv build/Redframe.app /Applications/
```

With no signing certificate, macOS asks for permissions again after each rebuild. To keep them,
run `./scripts/make-dev-cert.sh` once before you build. It makes a certificate that works only on
your Mac.

- Record a display, one window, or an area you drag out. Add system audio and the microphone if
  you want them.
- Facecam: turn on Camera on Home to record your camera with the screen. A live bubble shows
  you while you get ready and while you record; drag it to another corner. In the editor, the
  Camera tab sets the shape (circle, square, wide), corner, size, framing, mirror, border and
  shadow, and can blur or remove your background. Drag on the Camera track to hide the camera
  or fill the frame with it for a stretch. While the screen is zoomed in, the bubble moves
  aside so it does not cover the cursor.
- Captions: the Captions tab makes captions from what you say. Speech recognition runs on this
  Mac, from the isolated voice when there is one. Captions show over the video (box or text
  style, bottom or top, with the spoken word colored), and exports save an .srt subtitle file
  beside the video, timed for your cuts and speed-ups. Click a line in the transcript to fix
  its words or remove it, choose the spoken language, or copy the whole transcript.
- Voice isolation: after a recording, Redframe takes the background noise out of the
  microphone with Apple's voice isolation model and saves it as `voice.m4a` next to the movie.
  The preview and exports use it; turn off Isolate voice in the Audio tab to hear the
  microphone as recorded.
- Redframe draws the cursor itself: larger, smoothed, gliding between stops, with click ripples and
  motion blur.
- Zooms are made for you where you click and type. Every zoom stays editable on the timeline.
- Trim, cut, and speed up slow stretches (or let Redframe find the quiet parts).
- Frame the video on a background with padding, rounded corners and a shadow: a preset (more
  behind Show more), colors from a screenshot, a blur of the content itself, or your own
  color or image. Add a texture (grain, dots, grid or lines). Pick a canvas shape (16:9, 4:3,
  1:1, 9:16).
- A live mic level meter shows on Home and in the recording controls; the timeline clip shows the
  recording's waveform.
- Export MP4 (H.264 + AAC) or GIF.
- Press ⌥⇧2 in any app, click a window, and Redframe records it after the countdown. ⌃⌥⇧3
  records the screen under the pointer, and ⌃⌥⇧4 an area you drag (the screenshot keys plus ⌃).
  Press the same keys again to stop. The menu bar has the window command too.
- Pause and resume a recording; the movie has no gap.
- Take screenshots of a display, a window or an area, from Home, from the menu bar, or from
  anywhere with ⌥⇧3 (screen under the pointer), ⌥⇧4 (area) and ⌥⇧5 (front window).
  ⌥⇧6 (Capture Previous Area) captures the same area as the last area screenshot, with no
  picker; Redframe remembers it after a restart.
  A small panel offers Copy, Edit, Pin, Show in Finder and Trash. Screenshot thumbnails on
  Home have a Copy button too. Drag its thumbnail into any
  app, or click it to edit. A new screenshot has no background, so Copy gives exactly what was
  on screen; add framing in the editor if you want it. Crop in the editor (drag the box's
  corners or edges, or drag a new box). Export as PNG or copy to the clipboard. The Copy
  button's menu has **Copy Text** (⇧⌘C), which copies the text in the screenshot (inside the
  crop). "Save Frame" in
  the video editor saves the frame under the playhead the same way.
- Mark up a screenshot: arrows, boxes, text, highlights, redactions (a mosaic that hides what
  is under it) and numbered steps. Pick a tool in the toolbar (or press V, A, R, T, H, B or N)
  and drag on the picture. Click a placed mark (with any tool) to select it, drag it or its
  handles, and press Delete to remove it. A new text mark takes your typing at once; double-click
  a text mark to change its words. The Markup section in the inspector sets the color, the size
  and the words. Marks stay on the same pixels when you crop or reframe.
- Zoom the editor preview: ⌘+ and ⌘− (screenshots), ⌘-scroll at the pointer, or the control in
  the corner. Scroll to pan; ⌘0 or "Fit" shows it all.
- Home shows app icons and a live preview of the chosen display or window, and keeps the list
  current by itself. The library has search, All / Recordings / Screenshots tabs, day groups and
  friendly dates. Rest the pointer on a recording's card for a second to play it, muted. The View
  button next to the search shows items as cards or a list, sets the card size (also ⌘+, ⌘−, ⌘0)
  and the order; double-click a card's title (or use the pencil button) to rename an item.
- Pin a screenshot: it floats above other windows. Drag it into any app; Esc or a double-click
  closes it.
- Redframe lives in the menu bar. Closing Home keeps it running so the shortcuts work; with no
  Redframe window open it has no Dock icon. The menu records, captures, opens Redframe and Settings.
- Settings (⌘,): open at login, the screenshot panel, auto-copy, hide desktop icons, the
  pointer in screenshots, the shortcuts, where exports go, and the update check.
- The update check asks GitHub for the newest release a few times a day. It sends nothing else.
  Turn it off in Settings > General.
- Deleting moves items to the Trash, with Undo on Home for a few seconds.

## Develop

```sh
blood test src/                                          # run the tests
blood build --dev -o build/redframe-dev && ./build/redframe-dev   # run without a bundle
```

A development build has no version, so it never checks for updates. Its permissions belong to
the terminal app that starts it.

To publish a release:

1. Raise `version` in `package.blood`, and commit.
2. Run `./scripts/release.sh --publish`. It builds and signs `build/Redframe-<version>.zip`, tags
   the commit and creates the GitHub release.

Sign every release with the same certificate: macOS then keeps people's permissions when they
update. Keep a backup of it (Keychain Access > File > Export Items).

## Use

1. Pick **Display**, **Window** or **Area**, set the audio and the countdown, and press
   **Record**. For an area, drag over the part of the screen you want.
2. Press **Stop** in the floating controls to stop (or press the recording shortcut again). The editor opens. The floating controls can pause and resume; discarding takes a
   second click.
3. In the editor:
   - **Timeline:** drag the white handles to trim. Drag on the clip to cut a stretch. Drag on the
     zoom or speed track to add a region. Drag a region to move it, or its edges to resize it.
     Click a region to select it. ⌘+ and ⌘− zoom the timeline (or ⌘-scroll on it), ⌘0 shows
     all of it, and a sideways scroll pans.
   - **Keys:** Space plays and pauses. ← and → step one frame (with ⇧, one second). Delete
     removes the selection. ⌘Z and ⇧⌘Z undo and redo. ⌘E exports. In the export sheet,
     Return opens the file and Esc closes the sheet.
   - **Inspector:** Look (background, padding, corners, shadow, canvas shape), Cursor, Zoom
     (zoom scale and pace, automatic zoom), Camera (the facecam, for recordings with one),
     Audio, Captions, Export.
4. Exports go to `~/Movies/Redframe/Exports`, or the folder chosen in Settings. The finished sheet
   can open, show or copy the file.

Recordings live in `~/Movies/Redframe/<date and time>/`. Edits are saved beside each recording in
`project.json` and never change the recording. If `project.json` cannot be read, Redframe keeps it
as `project.json.bak` and starts fresh. Settings are in `~/Movies/Redframe/.settings.json`.

### Command-line flags

| Flag | Effect |
| --- | --- |
| `--record SECONDS` | Records the main display at once, with no countdown, then opens the editor. |
| `--open DIR` | Opens the recording in `DIR`. |
| `--export` | Exports the opened recording with its saved settings. |
| `--play` | Starts playback when the editor opens. |

Set `REDFRAME_LOG=1` to print export progress to stderr.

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
| `src/audio.blood` | Microphone meters, the Home monitor rules, waveform loading and bucketing, voice isolation state. |
| `src/rec.blood`, `src/timeline.blood`, `src/cursor.blood`, `src/camera.blood`, `src/project.blood`, `src/plan.blood` | Core algorithms (unit tested). |
| `src/store.blood` | Library, recording and project files. |
| `src/settings.blood` | Settings and the Settings window. |
| `src/native.blood` | The native calls: `Native` (a service; `Native.Live` forwards to the extern `NativeSys`). |
| `src/fake_tests.blood` | A fake `Native` and state-flow tests that drive `redframe.app.on` end to end. |
| `native/capture.m` | Permissions, sources, recording (pause, failure handling), input sampling, area picker, hotkeys. |
| `native/still.m` | Screenshots. |
| `native/render.m` | Compositor, preview player, export, thumbnails. |
| `native/menubar.m` | Menu bar item, Settings helpers (folder picker, login item), Trash with undo, screen frames. |
| `native/pin.m` | Dragging out of the screenshot panel, pinned screenshots, copying files. |
| `native/audio.m` | The microphone level meter, the Home microphone monitor, waveform peaks, voice isolation (AUSoundIsolation, offline). |

A recording folder holds `screen.mov` (HEVC, captured without the cursor), `events.tsv` (pointer,
click and key events), `cursors/` (the cursor shapes seen), `meta.json`, `project.json`,
`thumb.jpg` and `waveform.bin` (cached audio peaks for the timeline, made on first open).

Run the tests with `blood test src/`.

## License

[MIT](LICENSE)
