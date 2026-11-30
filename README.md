# Hammerspoon Logitech tools

Replacements for Logi Options+ on a Mac, **built for [Hammerspoon 2](https://www.hammerspoon.org/2/)** (the JavaScript rewrite of
Hammerspoon). They are not meant for Hammerspoon 1 or its Lua config: the examples below use the HS2 JavaScript API
(`hs.http.openWebSocket`, `hs.task`, `hs.eventtap`, `hs.ui`, ...).

One Swift package, three programs:

| Target | What it is | How HS2 uses it |
|---|---|---|
| `mxd` | Helper for the **MX Master 4** mouse: Gesture button, Actions Ring, haptics, SmartShift, DPI, battery | HS2 starts it and talks to it over a loopback websocket (port 49312) |
| `mxkd` | Helper for the **MX Keys** keyboard: hot-key capture, Fn lock, backlight, battery, Easy-Switch | HS2 starts it and talks to it over a loopback websocket (port 49313) |
| `BrioManager` | A small app for the **Brio 4K** webcam: UVC controls, zoom presets, face centering | A normal app; HS2 just launches or quits it |

Without Logi Options+ nothing reports the mouse's special buttons or the keyboard's hot keys to macOS. They only speak Logitech's HID++
protocol, which these helpers speak for you. **Do not run Logi Options+ at the same time**: both fight over the same device controls.

## Requirements

- Apple Silicon Mac, macOS 14 or later (Brio Manager's minimum; the helpers are built for arm64)
- Xcode or the Xcode command-line tools, with a Swift 5.9+ toolchain (`xcode-select --install`)
- [Hammerspoon 2](https://www.hammerspoon.org/2/)
- The devices: MX Master 4 (Bluetooth or Logi Bolt), MX Keys (Bluetooth or Logi Bolt), Brio 4K (USB)

## Build

```sh
git clone https://github.com/pantulis/hammerspoon-logitech-tools
cd hammerspoon-logitech-tools
scripts/build.sh                  # builds all three into build/
scripts/build.sh mxd              # or one target: mxd | mxkd | brio
scripts/build.sh --install        # also installs them
```

Everything is ad-hoc signed (no developer account needed). `--install` copies:

- `mxd` and `mxkd` to `~/.config/hammerspoon2/bin/` (the directory the examples below start them from)
- `Brio Manager.app` to `/Applications`

Quit and relaunch Hammerspoon 2 after installing a helper, because HS2 caches the modules that start it.

### Permissions

macOS asks for these the first time each program runs:

- **Input Monitoring** for `mxd` and `mxkd` (System Settings › Privacy & Security › Input Monitoring). Each helper embeds its own
  `Info.plist` so it shows up there by name. Without it the helper can't read the devices.
- **Camera** for Brio Manager.
- Hammerspoon 2 itself needs **Accessibility** for the `hs.eventtap` examples.

If a helper is missing the permission it simply sees no device. Grant it, then restart Hammerspoon 2.

## How HS2 talks to the helpers

Both helpers use the same small protocol. There is no CLI to learn: your Hammerspoon config is the client.

1. HS2 starts the helper binary with `hs.task`. The helper exits on its own when Hammerspoon exits, handing the buttons back.
2. The helper listens on **`127.0.0.1` only** (`ws://127.0.0.1:49312/mouse` for `mxd`, `ws://127.0.0.1:49313/keyboard` for `mxkd`).
   Override the port with `--port`.
3. It creates a random token in `~/Library/Application Support/Auriteq/bridge-token` (mode 600, shared by both helpers).
   Your first frame must be `{"type":"hello","token":"<that token>"}`; anything before that, or with a wrong token, is dropped.
4. After that, every message in both directions is one JSON text frame with a `type`. Only one client at a time is trusted.

### A minimal client module

Save this as `~/.config/hammerspoon2/modules/logitech.js`. It starts a helper, authenticates, reconnects, and hands you the messages.
The sections below use it.

```js
// logitech.js: connect to an mxd / mxkd helper.   const mouse = require("./logitech.js")("mxd", 49312, "mouse")
const HOME = hs.fs.homeDirectory()
const TOKEN_FILE = HOME + "/Library/Application Support/Auriteq/bridge-token"

module.exports = function connectTo(helperName, port, path) {
  const helperPath = HOME + "/.config/hammerspoon2/bin/" + helperName
  let ws = null
  let task = null
  let listener = () => {}

  const readToken = () => {
    const text = hs.fs.read(TOKEN_FILE, 0, 0)
    return text ? text.trim() : null
  }

  function startHelper() {
    if (task || !hs.fs.exists(helperPath)) return
    task = hs.task.create(helperPath, [], () => { task = null }, { HOME, PATH: "/usr/bin:/bin" },
      (stream, data) => console.log("[" + helperName + "] " + String(data).trim()))
    task.start()
  }

  function connect() {
    const token = readToken()          // the helper creates it on first start; retry until it exists
    if (!token) return hs.timer.doAfter(2, connect)
    const socket = hs.http.openWebSocket("ws://127.0.0.1:" + port + "/" + path)
    if (!socket) return hs.timer.doAfter(2, connect)
    ws = socket
    const lost = () => { if (ws === socket) { ws = null; hs.timer.doAfter(2, connect) } }
    socket
      .setOpenCallback(() => socket.send(JSON.stringify({ type: "hello", v: 1, token })))
      .setMessageCallback(text => { try { listener(JSON.parse(text)) } catch (e) { console.error(e) } })
      .setCloseCallback(lost)
      .setErrorCallback(lost)
  }

  return {
    start(onMessage) { listener = onMessage; startHelper(); connect() },
    send(message) { if (ws) ws.send(JSON.stringify(message)) },
  }
}
```

The author's own config wraps each helper in a richer facade with getters and remembered settings (`modules/mx-master4/mx.js` and
`modules/mx-keys/keyboard.js` in the [hammerspoon2-cfg](https://github.com/pantulis/hammerspoon2-cfg) repo). The raw protocol below is
all you need. The client module and the examples are adapted from those working modules but were written for this README, not run as
printed, so treat them as starting points and watch the Hammerspoon console for errors.

## MX Master 4 (`mxd`)

Back, forward, middle click and the wheels are ordinary mouse events: use `hs.eventtap` for those. `mxd` adds what only HID++ can see
or change.

### Frames from `mxd`

| Frame | Meaning |
|---|---|
| `{"type":"ready","connected":bool,"name":"MX Master 4"}` | on hello, and whenever the mouse comes or goes |
| `{"type":"button","name":"gesture"\|"actions_ring"\|"mode_shift","down":bool}` | press/release of a button HID++ diverted |
| `{"type":"battery","percent":0-100,"charging":bool,"state":…,"level":"critical"\|"low"\|"good"\|"full"}` | on connect and when it changes; `state` is `discharging`, `charging`, `charging_final`, `charging_slow`, `full` or `error` |
| `{"type":"dpi","dpi":1600,"default":1000,"min":200,"max":8000,"step":50}` | pointer resolution |
| `{"type":"smartshift","mode":"auto"\|"ratchet"\|"freespin","threshold":1-50,"force":1-100}` | wheel mode (changes when you press Mode shift) |
| `{"type":"haptics","enabled":bool,"level":0-100}` | haptic strength |
| `{"type":"force","value":n,"min":n,"max":n,"default":n}` | how hard the Actions Ring must be pressed |
| `{"type":"wheel","invert":bool,"thumb_invert":bool}` | wheel directions inside the mouse |
| `{"type":"hosts","count":n,"current":n}` | Easy-Switch channels |

### Frames to `mxd`

| Frame | Effect |
|---|---|
| `{"type":"haptic","waveform":0}` | one haptic pulse |
| `{"type":"capture","name":"mode_shift","on":true}` | also report an optional button (while captured it stops doing its normal job) |
| `{"type":"smartshift","mode":"auto","threshold":10,"force":50}` | any subset of the fields |
| `{"type":"haptics","enabled":true,"level":60}` | any subset |
| `{"type":"force","value":n}` | Actions Ring press force |
| `{"type":"wheel","invert":false,"thumb_invert":true}` | any subset |
| `{"type":"dpi","value":1600}` | snapped to the mouse's steps |
| `{"type":"host","index":2}` | switch to another Easy-Switch channel (the mouse leaves this Mac) |
| `{"type":"status"}` | resend everything |

The Gesture button and the Actions Ring (the haptic panel) are diverted for as long as `mxd` runs; they report nothing to macOS
without it. Settings you send are kept by the mouse itself, but the divert is volatile, so `mxd` re-applies it on every reconnect.

### Examples

A button handler: the Gesture button opens Mission Control, and the Actions Ring answers with a haptic pulse.

```js
// ~/.config/hammerspoon2/modules/mouse.js
const mouse = require("./logitech.js")("mxd", 49312, "mouse")

mouse.start(msg => {
  if (msg.type === "button" && msg.down) {
    if (msg.name === "gesture") hs.eventtap.keyStroke(["ctrl"], "up")      // Mission Control
    if (msg.name === "actions_ring") {
      mouse.send({ type: "haptic", waveform: 0 })                          // acknowledge with a pulse
      hs.task.shell("/usr/bin/open -b com.apple.finder")
    }
  }
})
```

Tune the wheel and the pointer whenever the mouse connects (the helper sends `ready` again after a reconnect):

```js
mouse.start(msg => {
  if (msg.type === "ready" && msg.connected) {
    mouse.send({ type: "smartshift", mode: "ratchet", threshold: 15 })
    mouse.send({ type: "dpi", value: 1600 })
    mouse.send({ type: "haptics", enabled: true, level: 40 })
  }
})
```

Warn on low battery (the mouse reports changes itself):

```js
mouse.start(msg => {
  if (msg.type === "battery" && msg.level === "low" && !msg.charging) {
    hs.ui.alert("Mouse battery " + msg.percent + "%").duration(3).show()
  }
})
```

Use the Gesture button as a modifier: hold it and the scroll wheel switches desktops. Track `down` yourself and read the wheel with
`hs.eventtap`:

```js
let gestureHeld = false
mouse.start(msg => { if (msg.type === "button" && msg.name === "gesture") gestureHeld = msg.down })

hs.eventtap.addWatcher([hs.eventtap.eventTypes.scrollWheel], event => {
  if (!gestureHeld) return hs.eventtap.emit
  hs.eventtap.keyStroke(["ctrl"], event.scrollingDeltaY > 0 ? "left" : "right")
  return hs.eventtap.consume
}, false).start()
```

Make a context-aware button: check the frontmost app, then act.

```js
mouse.start(msg => {
  if (msg.type !== "button" || msg.name !== "actions_ring" || !msg.down) return
  const app = hs.application.frontmost()
  if (app && app.bundleID === "com.apple.Safari") hs.eventtap.keyStroke(["cmd"], "t")
  else hs.eventtap.keyStroke(["cmd", "shift"], "4")
})
```

## MX Keys (`mxkd`)

### Frames from `mxkd`

| Frame | Meaning |
|---|---|
| `{"type":"ready","connected":bool,"name":"MX Keys Wireless Keyboard"}` | on hello, and whenever the keyboard comes or goes |
| `{"type":"battery","percent":0-100,"charging":bool,"state":…}` | on connect and when it changes |
| `{"type":"backlight","enabled":bool,"level":n,"levels":n}` | the level follows the keyboard's own automatic mode |
| `{"type":"fn","inverted":bool}` | `true`: F1-F12 are plain function keys; `false`: media keys (Fn gives function keys) |
| `{"type":"hosts","count":n,"current":n}` | Easy-Switch channels |
| `{"type":"platform","os":"macos"\|"windows"\|"ios"\|"android"\|"linux"\|"chrome"\|"unknown"}` | the OS the keyboard lays its modifier keys out for |
| `{"type":"keys","names":[…]}` | the keys this keyboard lets you take over |
| `{"type":"key","name":"screen_capture","down":bool}` | only for keys you captured |

### Frames to `mxkd`

| Frame | Effect |
|---|---|
| `{"type":"capture","name":"screen_capture","on":true}` | report that key to your script instead of letting it act; `on:false` gives it back |
| `{"type":"backlight","enabled":true,"level":3}` | any subset |
| `{"type":"fn","inverted":true}` | choose function keys or media keys |
| `{"type":"platform","os":"macos"}` | set the layout the keyboard assumes |
| `{"type":"host","index":2}` | switch to another Easy-Switch channel (the keyboard leaves this Mac) |
| `{"type":"status"}` | resend everything |

### Capturable keys

`brightness_down`, `brightness_up`, `mission_control`, `launchpad`, `show_desktop`, `backlight_down`, `backlight_up`, `previous_track`,
`play_pause`, `next_track`, `mute`, `volume_down`, `volume_up`, `calculator`, `screen_capture`, `context_menu`, `screen_lock`.

Only the keys this keyboard reports as divertable are offered (see the `keys` frame). Easy-Switch and the arrow keys are deliberately
never offered, since taking them would break host switching or navigation. **Fn itself can't be seen**: it is handled in the
keyboard's firmware and no event reaches macOS. What you can see is the Fn **lock** (Fn+Esc) through the `fn` frame, and which
function a row key sends depends on that setting: with media keys on, a key such as `volume_up` can be captured by name; with function
keys on, F12 arrives as an ordinary key event (key code 111) for `hs.eventtap` or `hs.hotkey`.

A captured key stops doing its normal job, so only capture keys you give an action to. Captured keys send one `down` and one `up`;
repeat while held yourself if you want it.

### Examples

Take over the Screenshot key, and log the Fn lock mode when it flips:

```js
// ~/.config/hammerspoon2/modules/keyboard.js
const keyboard = require("./logitech.js")("mxkd", 49313, "keyboard")

keyboard.start(msg => {
  if (msg.type === "ready" && msg.connected) keyboard.send({ type: "capture", name: "screen_capture", on: true })
  if (msg.type === "key" && msg.name === "screen_capture" && msg.down) hs.task.shell("/usr/bin/open -b com.apple.Preview")
  if (msg.type === "fn") console.log(msg.inverted ? "FN KEYS" : "MEDIA KEYS")
})
```

Give the volume keys another job, with repeat while held:

```js
let repeat = null
const adjust = delta => {
  const out = hs.audiodevice.defaultOutputDevice()
  if (out && out.volume !== null) out.volume = Math.max(0, Math.min(1, out.volume + delta))
}

keyboard.start(msg => {
  if (msg.type === "ready" && msg.connected) {
    ["volume_up", "volume_down"].forEach(name => keyboard.send({ type: "capture", name, on: true }))
  }
  if (msg.type !== "key" || !["volume_up", "volume_down"].includes(msg.name)) return
  const delta = msg.name === "volume_up" ? 0.1 : -0.1
  if (repeat) { repeat.stop(); repeat = null }
  if (msg.down) {
    adjust(delta)
    repeat = hs.timer.doAfter(0.4, () => { repeat = hs.timer.doEvery(0.12, () => adjust(delta)) })
  }
})
```

Set the keyboard up when it connects, and warn when its battery runs low:

```js
keyboard.start(msg => {
  if (msg.type === "ready" && msg.connected) {
    keyboard.send({ type: "fn", inverted: true })                       // F1-F12 are function keys
    keyboard.send({ type: "backlight", enabled: true, level: 4 })
    keyboard.send({ type: "platform", os: "macos" })
  }
  if (msg.type === "battery" && msg.percent <= 15 && !msg.charging) {
    hs.ui.alert("Keyboard battery " + msg.percent + "%").duration(3).show()
  }
})
```

Switch both devices to another computer with one shortcut (each leaves this Mac, so keep a way back on the other one):

```js
hs.hotkey.bind(["ctrl", "alt", "cmd"], "2", () => {
  keyboard.send({ type: "host", index: 2 })
  mouse.send({ type: "host", index: 2 })
})
```

## Brio Manager (`BrioManager`)

Brio Manager is a normal macOS app, not a helper: it has no websocket, so there is nothing to send it. It exists because the camera's
controls live in UVC, and only one process can open the camera's control interface at a time. It offers pan, tilt and zoom (with
×1, ×1.5, ×1.75, ×2, ×2.5 and ×3 presets), a "center on my face" button, exposure, image and white-balance controls, and focus,
and it remembers the framing you set. Its bundle identifier is **`net.lupion.briomanager`**.

From HS2 you launch, focus or quit it. Toggle it from a key (the MX Keys Screenshot key in the example):

```js
const BRIO = "net.lupion.briomanager"

const toggleBrio = () => {
  const running = hs.application.matchingBundleID(BRIO)
  if (running) running.kill()                       // quits the app
  else hs.task.shell("/usr/bin/open -b " + BRIO)
}

keyboard.start(msg => {
  if (msg.type === "ready" && msg.connected) keyboard.send({ type: "capture", name: "screen_capture", on: true })
  if (msg.type === "key" && msg.name === "screen_capture" && msg.down) toggleBrio()
})
```

Since the app takes the camera's control interface exclusively, close it when you are done to let other tools adjust the camera.

## Troubleshooting

- **Nothing happens / no device**: Input Monitoring is not granted to `mxd` or `mxkd`, or Logi Options+ is still running (quit it).
- **`helper not installed`**: run `scripts/build.sh --install`, then relaunch Hammerspoon 2.
- **Rejected a connection with a bad token**: `~/Library/Application Support/Auriteq/bridge-token` changed after your client read it;
  reconnect so it reads the file again.
- **The Gesture or Actions Ring buttons do nothing in macOS**: expected. They only exist for macOS while `mxd` is running and your script
  gives them an action.
- **Port already in use**: only one `mxd` and one `mxkd` can run; a second helper exits at once without touching the device. Run
  `pgrep -l mxd` to find the other.
- Run a helper by hand with `--debug` (for example `~/.config/hammerspoon2/bin/mxkd --debug`) to see the HID++ traffic. Stop the
  copy Hammerspoon started first.

## Credits

- **[Mouser](https://github.com/TomBadash/Mouser)** by Tom Badash (MIT): an open-source, fully local replacement for Logi Options+. Its
  HID++ code (`core/hid_gesture.py`, `core/logi_device_catalog.py`) was the reference for talking to the MX Master over IOKit HID, for the
  feature lookup, for diverting buttons with REPROG_V4 and for the haptic feature, and for the control IDs of the Gesture button and
  Actions Ring. `mxd` is a Swift rewrite for Hammerspoon 2, not a copy of its code.
- The USB Video Class specification, for Brio Manager's camera controls, and Apple's Vision and AVFoundation frameworks for face
  centering and the preview.

## License

[MIT](LICENSE), the same license as Mouser.

## Notes for contributors

- `Sources/mxd/Link.swift` and `Sources/mxkd/Link.swift` are identical, and the two `Hidpp.swift` files differ only by a
  duplicate-reply guard in `mxkd`. Folding them into a shared library target is the obvious next step, but the guard changes `mxd`'s
  behaviour, so test it on the mouse first.
- Each helper embeds its `Resources/<name>/Info.plist` in the binary, so macOS can name it in the Input Monitoring list.
- The protocol is documented at the top of `Sources/mxd/main.swift` and `Sources/mxkd/main.swift`.
