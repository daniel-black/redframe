# Redframe

Redframe is a free, open-source screen recorder, video editor and screenshot tool for macOS.
Your recordings and screenshots stay on your Mac. Redframe is written in
[Blood](https://github.com/anomalyco/blood), with a thin Objective-C layer for the macOS media
APIs.

## Features

**Record**

- Record a display, a window or an area. Add system audio, the microphone and your camera.
- Pause and resume a recording. The movie has no gap.
- A live bubble shows your camera before and during the recording. Drag it to a corner.
- A level meter shows the microphone on Home and in the recording controls.
- Redframe can show the keyboard shortcuts you press, such as ⌘C, in the video. It never shows
  plain typing.
- Notification banners do not show in recordings and screenshots. You still see them on your
  screen. Turn this off in Settings > General.

**Edit**

- Trim, cut and speed up parts of the video. Redframe can find the quiet parts for you.
- If you stop a recording with the Stop button, Redframe cuts the end where your pointer moves
  to it. Drag the end of the clip to bring it back.
- Redframe adds zooms where you click and type. You can change each zoom on the timeline.
- Redframe draws the cursor larger and smoother, with click ripples and motion blur.
- Put the video on a background with padding, rounded corners and a shadow. Use a preset, your
  own color or image, or a blur of the video. Add a texture: grain, dots, grid or lines.
- Set the canvas shape: 16:9, 4:3, 1:1, 9:16, or Card (always 1200 × 630).
- Set the camera's shape, corner, size, border and shadow. Blur or remove your background.
  Hide the camera, or fill the frame with it, for part of the video. The camera moves aside
  when the video zooms in on the cursor.
- Make captions from your speech. Speech recognition runs on your Mac. Fix the words in the
  transcript. Exports include an `.srt` subtitle file.
- Redframe removes background noise from the microphone. To hear the original sound, turn off
  **Isolate voice** in the Audio tab.
- Export MP4 (H.264 and AAC) or GIF. Share an export to Messages, Mail, AirDrop and more.

**Screenshots**

- Capture a display, a window or an area. Use Home, the menu bar or a shortcut.
- After a capture, a panel shows Copy, Edit, Share, Pin, Show in Finder and Trash. You can drag
  the thumbnail into any app.
- Crop, and add a background. Mark up with arrows, boxes, text, highlights, spotlights (the
  rest of the picture is dimmed), redactions and numbered steps.
- **Copy Text** (⇧⌘C) copies the text in the screenshot.
- Pin a screenshot to keep it on top of other windows.
- **Save Frame** in the video editor saves the current frame as a screenshot.

**Library**

- Home shows all recordings and screenshots, with search, tabs and day groups.
- Show items as cards or as a list. Set the card size and the order with the **View** button.
- Rest the pointer on a recording's card to play it without sound.
- Deleted items go to the Trash. Home shows Undo for a few seconds.

**App**

- Redframe stays in the menu bar, so the shortcuts work when Home is closed.
- Redframe updates itself. When a new version is ready, click Install Update. Turn off the
  checks in Settings > General.

## Install

Redframe needs macOS 15 or later on a Mac with Apple Silicon.

### Download

1. Download `Redframe-<version>.zip` from the
   [latest release](https://github.com/daniel-black/redframe/releases/latest).
2. Unzip it. Move **Redframe** to the **Applications** folder.
3. Open Redframe. macOS blocks the app, because Apple did not check it. Click **Done**.
4. Open **System Settings > Privacy & Security**. Click **Open Anyway** next to Redframe, and
   enter your password.

This Terminal command does steps 3 and 4:

```sh
xattr -dr com.apple.quarantine /Applications/Redframe.app
```

When macOS asks for Screen Recording permission, allow Redframe. Then quit and reopen Redframe.

Redframe 0.1.3 and later update themselves (Redframe > Check for Updates…). Your permissions
stay. To update from an older version, download the new version and replace the old app once.

### Build from source

You need the Xcode Command Line Tools (`xcode-select --install`) and
[Blood](https://github.com/anomalyco/blood) 0.0.24. An app that you build yourself opens with no
warning.

```sh
git clone https://github.com/daniel-black/redframe.git
cd redframe
./scripts/make-dev-cert.sh   # once: keeps your permissions across rebuilds
./scripts/bundle.sh
mv build/Redframe.app /Applications/
```

The certificate works only on your Mac. Without it, macOS asks for permissions again after
each rebuild.

## Use

1. On Home, pick **Display**, **Window** or **Area**. Set the audio, the camera and the
   countdown.
2. Click **Record**. For an area, drag over the part of the screen that you want.
3. Click **Stop** in the recording controls, or press the shortcut again. The editor opens.
4. Edit the video. To export it, press ⌘E.

### Shortcuts

These shortcuts work in all apps. Press a recording shortcut again to stop.

| Source | Record | Screenshot |
| --- | --- | --- |
| Screen under the pointer | ⌃⌥⇧3 | ⌥⇧3 |
| Window | ⌥⇧2 (click a window) | ⌥⇧5 (front window) |
| Area | ⌃⌥⇧4 | ⌥⇧4 |
| Previous area | | ⌥⇧6 |

⇧⌘2 also stops a recording or cancels the countdown.

### Editor keys

- Space: play or pause.
- ← and →: step one frame. Add ⇧ to step one second.
- Delete: remove the selection.
- ⌘Z and ⇧⌘Z: undo and redo.
- ⌘+, ⌘− and ⌘0: zoom the timeline, or the preview of a screenshot.
- Screenshot tools: V, A, R, T, H, B and N.

### Command line and AI agents

The Redframe binary is also a command-line tool. Scripts and AI agents can use it. Each command
opens no window, prints one JSON object and exits (0 success, 1 failed, 2 bad usage).

```sh
ln -s /Applications/Redframe.app/Contents/MacOS/redframe ~/.local/bin/redframe   # once; any folder on your PATH

redframe screenshot --app Chrome --title localhost --out ~/Desktop/app.png
redframe text --front                              # the text in the front window, as JSON
redframe record --app Chrome --seconds 10 --out ~/Desktop/demo.mp4
redframe export "DIR" --out ~/Desktop/clip.gif     # .mp4, .gif, .png or .jpg
redframe sources                                   # the displays and windows, with their IDs
redframe list                                      # the library, newest first
redframe doctor                                    # the version, the permission and the agent settings
redframe help                                      # all the options
```

A source is `--app NAME`, `--title TEXT`, `--window ID`, `--front`, `--display ID` or
`--area X,Y,W,H`. A screenshot with `--out` is at most 1600 pixels wide (`--max-width 0`: full
size). Without `--out`, it goes into the library. An export uses the saved edits and does not
change them. A failure has an `error` message and a `code`, such as `blocked` or `busy`.

macOS checks the Screen Recording permission of the app that starts the command, such as your
terminal, and not the permission of Redframe.

**Safety.** Settings > Agents controls the capture commands:

- **Allow screen capture** turns them all off.
- The apps that agents never capture are left out of display and area captures, and refused as
  windows. The default list has the common password managers (1Password, Bitwarden, Dashlane,
  Enpass, Keeper, KeePassXC, LastPass, MacPass, NordPass, Proton Pass, RoboForm, Strongbox and
  Apple Passwords) and messaging apps (Messages, WhatsApp and Signal). Use **Add App…** and
  **Remove** to change it. An entry also blocks the other builds of the app (its sub-IDs).
- The menu bar icon blinks at each capture and stays red while an agent records.
- **Show Log** shows `~/Movies/Redframe/.agent-log.jsonl`: one line for each capture or refusal.

One capture command runs at a time. While `redframe record` runs, other capture commands fail
with `busy`.

To teach an agent the commands, copy `skills/redframe` to its skills folder, for example
`~/.claude/skills/redframe` or `~/.config/opencode/skills/redframe`.

### Files

Redframe keeps each recording in `~/Movies/Redframe/<date and time>/`. Your edits go in
`project.json` in the same folder and never change the recording. Exports go to
`~/Movies/Redframe/Exports`, or to the folder that you set in Settings.

## Develop

```sh
blood test src/                                                 # run the tests
blood build --dev -o build/redframe-dev && ./build/redframe-dev   # run without a bundle
```

A development build uses the permissions of the terminal app. It never checks for updates.

If `build/Redframe.app` contains Sparkle (a signed build), delete it before `blood test`. Blood
refuses the symbolic links in `Sparkle.framework`.

| Flag | Effect |
| --- | --- |
| `--record SECONDS` | Records the main display with no countdown, then opens the editor. |
| `--open DIR` | Opens the recording in `DIR`. |
| `--export` | Exports the open recording with its saved settings. |
| `--play` | Starts playback when the editor opens. |
| `--keys` | Shows the keyboard shortcut sheet when the editor opens. |

Set `REDFRAME_LOG=1` to print the export progress.

### Release

1. Increase `version` in `package.blood`.
2. Optional: write what is new in `notes/<version>.md`, one `- ` line for each change.
3. Commit.
4. Run `./scripts/release.sh --publish`. The script builds and signs
   `build/Redframe-<version>.zip`, writes the update feed `appcast.xml`, tags the commit and
   makes the GitHub release.

Sign each release with the same certificate. If the certificate changes, users lose their
permissions when they update. Keep a backup of the certificate (Keychain Access > File > Export
Items).

Updates use [Sparkle](https://sparkle-project.org). `scripts/sparkle.sh` downloads it.
`release.sh` signs each update with a private key in your Keychain (account `redframe`).
Keep a backup of this key:
`~/.cache/redframe/sparkle-*/bin/generate_keys --account redframe -x key.txt`. Without
the key, Redframe cannot update itself. Users must then download the next version by hand.
Builds signed ad hoc do not include Sparkle.

### How it works

Blood code does the logic and all of the UI. The native code captures the screen
(ScreenCaptureKit), draws the frames (Core Image), plays the preview and writes the exports
(AVFoundation).

| Path | Contents |
| --- | --- |
| `main.blood` | The main loop: windows, timers, preview and thumbnails. |
| `src/app.blood` | The app state, the messages and the update function. |
| `src/home.blood`, `editor.blood`, `inspector.blood`, `tracks.blood`, `hud.blood`, `settings.blood` | The windows and views. |
| `src/rec.blood`, `timeline.blood`, `cursor.blood`, `camera.blood`, `project.blood`, `plan.blood` | The core algorithms. |
| `src/store.blood` | The library, recording and project files. |
| `src/cli.blood`, `native/cli.m` | The command-line mode (`redframe screenshot`, `text`, `record`, `export`, ...). |
| `src/native.blood` | The interface to the native code. |
| `src/*_tests.blood` | UI tests, and flow tests with a fake native layer. |
| `native/capture.m` | Permissions, recording, the pickers and the shortcuts. |
| `native/still.m` | Screenshots. |
| `native/render.m` | The compositor, the preview player, exports and thumbnails. |

A recording folder holds `screen.mov` (HEVC, without the cursor), `events.tsv` (pointer, click
and key events), the cursor shapes, `meta.json`, `project.json` and `thumb.jpg`. It can also hold
`camera.mov`, `voice.m4a` and `captions.json`.

## License

[MIT](LICENSE)
