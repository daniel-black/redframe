---
name: redframe
description: Take screenshots of the Mac screen, read the text on it, record short screen videos, and export Redframe recordings as MP4, GIF, PNG or JPEG, with the Redframe command-line interface. Use this skill when the user asks to capture or look at their screen, a window (such as a browser window with their app) or an area, to check what an app shows, to record a demo of a feature, or to export, list or find a Redframe recording or screenshot.
---

# Redframe

Redframe is a screen recorder and screenshot tool for macOS. Its binary is also a command-line
tool. Each command opens no window, prints one JSON object on stdout and exits.

## Find the command

Use the first one that exists:

1. `redframe` on the `PATH`
2. `/Applications/Redframe.app/Contents/MacOS/redframe`
3. `build/redframe-dev` or `build/redframe` in a Redframe source checkout

If something fails, run `redframe doctor` first. It shows the version, the Screen Recording
permission, the agent switch and the blocked apps.

## Read the result

- Exit code 0: success. The JSON has `"ok": true`.
- Exit code 1: the work failed. The JSON has `"ok": false`, an `error` message and a `code`.
- Exit code 2: bad usage (`"code": "usage"`). Run `redframe help`.

Paths in the JSON are absolute.

| `code` | What to do |
| --- | --- |
| `disabled` | Tell the user to turn on **Allow screen capture** in Redframe Settings > Agents. |
| `no_permission` | Tell the user to allow the app that runs you in System Settings > Privacy & Security > Screen & System Audio Recording, then quit and reopen that app. |
| `blocked` | The user never lets agents capture this app. Do not try another way. |
| `no_window` | The error lists the open windows. Pick one, or ask the user. |
| `busy` | Another `redframe` command captures now (often a recording). Wait, then try again. |
| `timeout`, `capture_failed`, `export_failed`, `io`, `not_found` | Report the error to the user. |

## Choose the source

`screenshot`, `text` and `record` take one source:

| Option | Source |
| --- | --- |
| (none) | The display under the pointer |
| `--app NAME` | The biggest window of the app whose name contains NAME (any case) |
| `--title TEXT` | The biggest window whose title contains TEXT. Use it with `--app` to pick one window. |
| `--window ID` | A window, by an ID from `redframe sources` |
| `--front` | The front window of another app |
| `--display ID` | A display, by an ID from `redframe sources` |
| `--area X,Y,W,H` | An area in points, from the top-left corner of the main display |

A browser window shows only its active tab. `--title` matches the active tab's title. If the tab
you need is not active, open it first, for example `open -a "Google Chrome" http://localhost:3000`.
A window does not have to be in front, but it must not be minimized.

## Commands

### Take a screenshot

```sh
redframe screenshot --app Chrome --title localhost --out /tmp/app.png
redframe screenshot --front --out /tmp/front.png
redframe screenshot --out /tmp/screen.jpg
```

- Use `--out` (`.png` or `.jpg`) for a screenshot that only you need. The user's library does
  not change. The image is at most 1600 pixels wide. `--max-width PX` changes this (`0`: full
  size).
- Without `--out`, the screenshot goes into the user's library at full size. Do this only when
  the user wants to keep it.
- `--cursor` shows the pointer.

Reply:

```json
{"ok":true,"path":"/tmp/app.png","kind":"still","format":"png","window":{"id":2,"app":"Google Chrome","title":"localhost:3000 - My App"},"width":1600,"height":1028,"bytes":412345}
```

Read the image at `path` to see it. Check `window` to make sure that you captured the window you
wanted.

### Read the text on the screen

```sh
redframe text --app Terminal
```

Reply: `{"ok":true,"window":{...},"width":...,"height":...,"text":"...","lines":[{"text","confidence","rect":[x,y,w,h]}]}`.
`rect` is in pixels of the capture, from its top-left corner. Text costs much less than an
image: use `text` when you only need the words, for example to read an error message.

### Record a video

```sh
redframe record --app Chrome --title localhost --seconds 10 --out /tmp/demo.mp4
redframe record --seconds 8 --out /tmp/demo.gif
```

- `--seconds N` is required (1 to 3600). The command returns when the recording is saved.
- The recording goes into the user's library. With `--out` (`.mp4` or `.gif`), Redframe also
  exports it with the default look.
- Add `--mic` or `--system-audio` only when the user asks for sound.
- To stop early, send SIGINT or SIGTERM to the process. The recording is kept.
- To show something during the recording, start `record` in the background, do the steps, then
  wait for it.

Reply: `{"ok":true,"path":"/tmp/demo.mp4","dir":"...","kind":"video","format":"mp4","window":{...},"duration":10.02,"bytes":1234567}`.

### Find displays and windows

```sh
redframe sources
```

Reply: `{"ok":true,"displays":[{"id","name","x","y","w","h","scale"}],"windows":[{"id","app","title","bundle","x","y","w","h"}]}`.

### List the library

```sh
redframe list
```

Reply: `{"ok":true,"items":[{"dir","kind","name","created","duration","source"}]}`, newest first.

### Export a recording or a screenshot

```sh
redframe export "DIR" --out /tmp/clip.mp4
redframe export "DIR" --format jpg            # to the user's Exports folder
```

- `DIR` is a `dir` from `redframe list` or `record`. Put it in quotes: the names contain spaces.
- The export uses the edits that the user saved in Redframe. It never changes them.
- The extension of `--out` sets the format: `mp4` or `gif` for a recording, `png` or `jpg` for a
  screenshot. An existing file at `--out` is replaced.
- The default limit is 1800 seconds. Change it with `--timeout SECONDS`.

## Rules

- A screenshot can show private data. Capture only what the user's task needs. Prefer a window
  to the whole display. Do not send images to another service unless the user asks.
- The user sees each capture: the Redframe menu bar icon blinks, and it stays red while you
  record. Each capture is in the agent log (Redframe Settings > Agents > Show Log).
- Do not try to work around `disabled` or `blocked`.
- Do not delete or change items in `~/Movies/Redframe` unless the user asks.
