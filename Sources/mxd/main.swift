import AppKit

// mxd: takes over the special buttons of a Logitech MX Master (Gesture button, Actions Ring) over HID++ and exposes them to a
// controlling script (Hammerspoon) on a loopback websocket. Replaces Logi Options+ for those buttons; do not run both.
//
// Script -> mxd (JSON text frames, after {"type":"hello","token":…}):
//   {"type":"haptic","waveform":0}        one haptic pulse on the mouse
//   {"type":"capture","name":"mode_shift","on":bool}   see (or stop seeing) an optional button; while captured it doesn't do its normal job
//   {"type":"smartshift","mode":"auto"|"ratchet"|"freespin","threshold":1-50,"force":1-100}   any subset of the fields
//   {"type":"haptics","enabled":bool,"level":0-100}        {"type":"force","value":n}      Actions Ring press force (see "force" frame)
//   {"type":"wheel","invert":bool,"thumb_invert":bool}      wheel directions inside the mouse (before macOS's own setting)
//   {"type":"host","index":n}                               switch the mouse to another Easy-Switch channel (it leaves this Mac)
//   {"type":"dpi","value":1600}           set the pointer resolution (snapped to the mouse's steps)
//   {"type":"status"}                      ask for a "ready" frame
// mxd -> script:
//   {"type":"ready","connected":bool,"name":"MX Master 4"}                 on hello and whenever the mouse comes or goes
//   {"type":"battery","percent":0-100,"charging":bool,"state":"discharging"|"charging"|"charging_final"|"charging_slow"|"full"|"error","level":"critical"|"low"|"good"|"full"}
//                                          on connect and whenever it changes (the mouse broadcasts; re-read every minute as a backstop)
//   {"type":"dpi","dpi":1600,"default":1000,"min":200,"max":8000,"step":50}   on connect and whenever it changes
//   {"type":"smartshift","mode":…,"threshold":n,"force":n}  {"type":"haptics","enabled":bool,"level":n}  {"type":"wheel","invert":bool,"thumb_invert":bool}
//   {"type":"force","value":n,"min":n,"max":n,"default":n}  {"type":"hosts","count":n,"current":n}     each on connect and whenever it changes
//   {"type":"button","name":"gesture"|"actions_ring"|"mode_shift","down":bool}

func log(_ message: String) {
	FileHandle.standardError.write(Data((message + "\n").utf8))
}

let arguments = CommandLine.arguments
func value(after flag: String) -> String? {
	guard let position = arguments.firstIndex(of: flag), position + 1 < arguments.count else { return nil }
	return arguments[position + 1]
}

let port = UInt16(value(after: "--port") ?? "") ?? 49312
let link = Link(port: port)
let mouse = Mouse(name: value(after: "--name") ?? "MX Master")
mouse.debug = arguments.contains("--debug")

func dpiFrame() -> [String: Any]? {
	guard let d = mouse.dpi else { return nil }
	return ["type": "dpi", "dpi": d.dpi, "default": d.defaultDpi, "min": d.min, "max": d.max, "step": d.step]
}

func settingFrame(_ kind: String) -> [String: Any]? {
	switch kind {
	case "smartshift": return mouse.smartShift.map { ["type": kind, "mode": $0.mode, "threshold": $0.threshold, "force": $0.force] }
	case "haptics": return mouse.haptics.map { ["type": kind, "enabled": $0.enabled, "level": $0.level] }
	case "force": return mouse.force.map { ["type": kind, "value": $0.value, "min": $0.min, "max": $0.max, "default": $0.standard] }
	case "wheel": return mouse.wheel.map { ["type": kind, "invert": $0.invert, "thumb_invert": $0.thumbInvert] }
	case "hosts": return mouse.hosts.map { ["type": kind, "count": $0.count, "current": $0.current] }
	default: return nil
	}
}
let settingKinds = ["smartshift", "haptics", "force", "wheel", "hosts"]
func sendSettings() { for kind in settingKinds { if let frame = settingFrame(kind) { link.send(frame) } } }

func batteryFrame() -> [String: Any]? {
	guard let b = mouse.battery else { return nil }
	return ["type": "battery", "percent": b.percent, "charging": b.charging, "state": b.state, "level": b.level]
}

func status() -> [String: Any] { ["type": "ready", "connected": mouse.isConnected, "name": mouse.name] }

mouse.onButton = { name, down in link.send(["type": "button", "name": name, "down": down]) }
mouse.onConnection = { _, _ in link.send(status()); if let frame = batteryFrame() { link.send(frame) }; if let frame = dpiFrame() { link.send(frame) }; sendSettings() }
mouse.onSetting = { kind in if let frame = settingFrame(kind) { link.send(frame) } }
mouse.onDpi = { _ in if let frame = dpiFrame() { link.send(frame) } }
mouse.onBattery = { _ in if let frame = batteryFrame() { link.send(frame) } }
link.onConnect = { link.send(status()); if let frame = batteryFrame() { link.send(frame) }; if let frame = dpiFrame() { link.send(frame) }; sendSettings() }
link.onMessage = { message in
	switch message["type"] as? String {
	case "haptic": mouse.pulse(UInt8(clamping: message["waveform"] as? Int ?? 0))
	case "smartshift": mouse.setSmartShift(mode: message["mode"] as? String, threshold: message["threshold"] as? Int, force: message["force"] as? Int)
	case "haptics": mouse.setHaptics(enabled: message["enabled"] as? Bool, level: message["level"] as? Int)
	case "force": if let value = message["value"] as? Int { mouse.setForce(value) }
	case "wheel": mouse.setWheel(invert: message["invert"] as? Bool, thumbInvert: message["thumb_invert"] as? Bool)
	case "host": if let index = message["index"] as? Int { mouse.switchHost(index) }
	case "dpi": if let value = message["value"] as? Int { mouse.setDpi(value) }
	case "capture": mouse.capture(message["name"] as? String ?? "", message["on"] as? Bool == true)
	case "status": link.send(status()); mouse.refreshBattery(); if let frame = batteryFrame() { link.send(frame) }; if let frame = dpiFrame() { link.send(frame) }; sendSettings()
	default: break
	}
}

// Only touch the mouse once we own the port: a duplicate helper must exit without diverting anything.
link.onReady = { mouse.start() }
link.start()

// Die with the controlling process (Hammerspoon starts us), so the buttons are handed back if it crashes.
let parent = getppid()
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
	if getppid() != parent { log("parent exited"); mouse.stop(); exit(0) }
}
var signalSources: [DispatchSourceSignal] = []
for signalNumber in [SIGTERM, SIGINT] {
	signal(signalNumber, SIG_IGN)
	let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
	source.setEventHandler { mouse.stop(); exit(0) }
	source.resume()
	signalSources.append(source)
}

RunLoop.main.run()
