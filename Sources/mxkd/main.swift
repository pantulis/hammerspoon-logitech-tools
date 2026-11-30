import AppKit

// mxkd: reads a Logitech MX Keys over HID++ and exposes it to a controlling script (Hammerspoon) on a loopback websocket.
// Do not run it together with Logi Options+: both want the keyboard's hot keys.
//
// Script -> mxkd (JSON text frames, after {"type":"hello","token":…}):
//   {"type":"capture","name":"screen_capture","on":bool}   report that key to the script instead of letting it act (see "keys" frame)
//   {"type":"backlight","enabled":bool,"level":0-7}        any subset; the keyboard's own automatic mode decides the rest
//   {"type":"fn","inverted":bool}                           true = F1-F12 are plain function keys, false = media keys
//   {"type":"host","index":n}                               switch the keyboard to another Easy-Switch channel (it leaves this Mac)
//   {"type":"platform","os":"macos"|"windows"|…}            which OS the keyboard lays its modifier keys out for
//   {"type":"status"}                                       resend everything
// mxkd -> script:
//   {"type":"ready","connected":bool,"name":"MX Keys Wireless Keyboard"}   on hello and whenever the keyboard comes or goes
//   {"type":"battery","percent":0-100,"charging":bool,"state":"discharging"|"charging"|"charging_final"|"charging_slow"|"full"|"error"}
//   {"type":"backlight","enabled":bool,"level":n,"levels":n}   {"type":"fn","inverted":bool}   {"type":"hosts","count":n,"current":n}
//   {"type":"platform","os":"macos"|"windows"|"ios"|"android"|"linux"|"chrome"|"unknown"}
//   {"type":"keys","names":["screen_capture",…]}            the keys this keyboard lets us take over
//   {"type":"key","name":"screen_capture","down":bool}      only for captured keys

func log(_ message: String) {
	FileHandle.standardError.write(Data((message + "\n").utf8))
}

let arguments = CommandLine.arguments
func value(after flag: String) -> String? {
	guard let position = arguments.firstIndex(of: flag), position + 1 < arguments.count else { return nil }
	return arguments[position + 1]
}

let port = UInt16(value(after: "--port") ?? "") ?? 49313
let link = Link(port: port)
let keyboard = Keyboard(name: value(after: "--name") ?? "MX Keys")
keyboard.debug = arguments.contains("--debug")

func frame(_ kind: String) -> [String: Any]? {
	switch kind {
	case "battery": return keyboard.battery.map { ["type": kind, "percent": $0.percent, "charging": $0.charging, "state": $0.state] }
	case "backlight": return keyboard.backlight.map { ["type": kind, "enabled": $0.enabled, "level": $0.level, "levels": $0.levels] }
	case "fn": return keyboard.fnInverted.map { ["type": kind, "inverted": $0] }
	case "hosts": return keyboard.hosts.map { ["type": kind, "count": $0.count, "current": $0.current] }
	case "platform": return keyboard.platform.map { ["type": kind, "os": $0] }
	case "keys": return keyboard.isConnected ? ["type": kind, "names": keyboard.capturable] : nil
	default: return nil
	}
}
let kinds = ["battery", "backlight", "fn", "hosts", "platform", "keys"]
func status() -> [String: Any] { ["type": "ready", "connected": keyboard.isConnected, "name": keyboard.name] }
func sendAll() { link.send(status()); for kind in kinds { if let f = frame(kind) { link.send(f) } } }

keyboard.onKey = { name, down in link.send(["type": "key", "name": name, "down": down]) }
keyboard.onConnection = { _, _ in sendAll() }
keyboard.onSetting = { kind in if let f = frame(kind) { link.send(f) } }
link.onConnect = { sendAll() }
link.onMessage = { message in
	switch message["type"] as? String {
	case "capture": keyboard.capture(message["name"] as? String ?? "", message["on"] as? Bool == true)
	case "backlight": keyboard.setBacklight(enabled: message["enabled"] as? Bool, level: message["level"] as? Int)
	case "fn": if let inverted = message["inverted"] as? Bool { keyboard.setFnInverted(inverted) }
	case "host": if let index = message["index"] as? Int { keyboard.switchHost(index) }
	case "platform": if let os = message["os"] as? String { keyboard.setPlatform(os) }
	case "status": sendAll()
	default: break
	}
}

// Only touch the keyboard once we own the port: a duplicate helper must exit without diverting anything.
link.onReady = { keyboard.start() }
link.start()

// Die with the controlling process (Hammerspoon starts us), so the keys are handed back if it crashes.
let parent = getppid()
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
	if getppid() != parent { log("parent exited"); keyboard.stop(); exit(0) }
}
var signalSources: [DispatchSourceSignal] = []
for signalNumber in [SIGTERM, SIGINT] {
	signal(signalNumber, SIG_IGN)
	let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
	source.setEventHandler { keyboard.stop(); exit(0) }
	source.resume()
	signalSources.append(source)
}

RunLoop.main.run()
