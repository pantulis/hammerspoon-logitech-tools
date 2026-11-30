# Logitech tools

Replacements for Logi Options+ on a Mac driven by [Hammerspoon 2](https://www.hammerspoon.org/2/). One Swift package, three programs:

| Target | What | Where it runs |
|---|---|---|
| `mxd` | MX Master 4 helper: Gesture button, Actions Ring, haptics, SmartShift, DPI, battery, over HID++ and a loopback websocket (port 49312) | started by Hammerspoon from `~/.config/hammerspoon2/bin/mxd` |
| `mxkd` | MX Keys helper: media/F-key capture, Fn-lock, backlight, battery, Easy-Switch, over HID++ and a loopback websocket (port 49313) | started by Hammerspoon from `~/.config/hammerspoon2/bin/mxkd` |
| `BrioManager` | App for the Brio 4K webcam: UVC controls, zoom presets and a face-centering button (`net.lupion.briomanager`) | `/Applications/Brio Manager.app` |

The Hammerspoon side lives in the config repo (`modules/mx-master4/`, `modules/mx-keys/`). Do not run Logi Options+ alongside the helpers.

## Build

    scripts/build.sh [mxd|mxkd|brio|all] [--install]

Everything is ad-hoc signed into `build/`. `--install` copies the helpers to `~/.config/hammerspoon2/bin/` and Brio Manager to `/Applications`.
Quit Hammerspoon 2 and relaunch it after installing a helper.

## Notes

- `Sources/mxd/Link.swift` and `Sources/mxkd/Link.swift` are identical, and the two `Hidpp.swift` files differ only by a duplicate-reply guard in `mxkd`.
  Folding them into a shared library target is the obvious next step, but the guard changes `mxd`'s behaviour, so test it on the mouse first.
- Each helper embeds its `Resources/<name>/Info.plist` in the binary so macOS can name it in the Input Monitoring list.
