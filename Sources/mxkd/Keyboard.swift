import AppKit
import IOKit.hid

struct Battery: Equatable { let percent: Int; let state: String; var charging: Bool { ["charging", "charging_final", "charging_slow"].contains(state) } }
/// BACKLIGHT2 (0x1982). `level` is 0..<levels; it only follows what the keyboard decides in its automatic mode.
struct Backlight: Equatable { let enabled: Bool; let level: Int; let levels: Int }
struct Hosts: Equatable { let count: Int; let current: Int }

/// A Logitech MX Keys over HID++ 2.0 (behind a Unifying/Bolt receiver or Bluetooth): battery, backlight, Fn-key inversion,
/// Easy-Switch host, the OS the keyboard thinks it is attached to, and the hot keys (diverted to the script on request).
final class Keyboard {
	/// Keys the script may take over, by CID (REPROG_V4). Easy-Switch and the arrow keys are deliberately not here: taking them over
	/// would break host switching or the arrows. Only controls the keyboard reports as divertable are offered.
	static let keys: [UInt16: String] = [
		0x00C7: "brightness_down", 0x00C8: "brightness_up", 0x00E0: "mission_control", 0x00E1: "launchpad", 0x006E: "show_desktop",
		0x00E2: "backlight_down", 0x00E3: "backlight_up", 0x00E4: "previous_track", 0x00E5: "play_pause", 0x00E6: "next_track",
		0x00E7: "mute", 0x00E8: "volume_down", 0x00E9: "volume_up",
		0x000A: "calculator", 0x00BF: "screen_capture", 0x00EA: "context_menu", 0x006F: "screen_lock",
	]
	static let platforms: [(name: String, bit: Int)] = [("linux", 0x0400), ("macos", 0x2000), ("windows", 0x0100), ("ios", 0x4000), ("android", 0x1000), ("chrome", 0x0800)]

	var onKey: ((String, Bool) -> Void)?
	var onConnection: ((Bool, String) -> Void)?
	var onSetting: ((String) -> Void)?   // "battery" | "backlight" | "fn" | "hosts" | "platform" | "keys"
	var debug = false
	private(set) var name = ""
	private(set) var battery: Battery?
	private(set) var backlight: Backlight?
	private(set) var fnInverted: Bool?
	private(set) var hosts: Hosts?
	private(set) var platform: String?
	private(set) var capturable: [String] = []
	var isConnected: Bool { link != nil }

	private let wanted: String
	private var link: Hidpp?
	private var reprog: UInt8?
	private var batteryFeature: UInt8?
	private var backlightFeature: UInt8?
	private var fnFeature: UInt8?
	private var pendingPlatform: String?
	private var hostFeature: UInt8?
	private var platformFeature: UInt8?
	private var backlightRaw: [UInt8] = []          // last config read, so a write only changes the field asked for
	private var platformChoices: [(platform: UInt8, os: String)] = []
	private var held = Set<UInt16>()
	private var captured = Set<UInt16>()
	private var ticks = 0
	private var searching = false
	private var manager: IOHIDManager?
	private var timer: Timer?

	init(name: String) { wanted = name }

	func start() {
		let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
		IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
		let context = Unmanaged.passUnretained(self).toOpaque()
		IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, _ in
			Unmanaged<Keyboard>.fromOpaque(context!).takeUnretainedValue().changed()
		}, context)
		IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
			Unmanaged<Keyboard>.fromOpaque(context!).takeUnretainedValue().changed()
		}, context)
		IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
		IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
		self.manager = manager
		NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
			self?.lost()
			DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.connect() }
		}
		timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
		connect()
	}

	/// Hands every captured key back to the keyboard and lets go of the device.
	func stop() {
		timer?.invalidate()
		if let link, let reprog { for cid in captured { _ = setDivert(link, reprog, cid, on: false) } }
		link?.close()
		link = nil
	}

	/// Start or stop reporting a key (by name). While captured it no longer does its normal job. Remembered across reconnects.
	func capture(_ key: String, _ on: Bool) {
		guard let cid = Self.keys.first(where: { $0.value == key })?.key else { return }
		if on { captured.insert(cid) } else { captured.remove(cid) }
		if let link, let reprog { _ = setDivert(link, reprog, cid, on: on) }
	}

	// MARK: connection

	private func changed() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.connect() } }

	private func connect() {
		guard link == nil, !searching else { return }
		searching = true
		defer { searching = false }
		let devices = (manager.flatMap { IOHIDManagerCopyDevices($0) as? Set<IOHIDDevice> } ?? []).sorted { $0.hashValue < $1.hashValue }
		for device in devices {
			guard let page = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int, page >= 0xFF00 else { continue }
			let candidate = Hidpp(device)
			guard candidate.open() else { continue }
			for index in [0xFF, 1, 2, 3, 4, 5, 6] as [UInt8] {
				candidate.index = index
				guard candidate.feature(0x0000, timeout: 0.2) != nil || candidate.request(0x00, 1, timeout: 0.2) != nil,
				      let found = candidate.deviceName(), found.contains(wanted) else { continue }
				adopt(candidate, name: found)
				return
			}
			candidate.close()
		}
	}

	private func adopt(_ candidate: Hidpp, name: String) {
		self.name = name
		reprog = candidate.feature(0x1B04)
		batteryFeature = candidate.feature(0x1000)
		backlightFeature = candidate.feature(0x1982)
		fnFeature = candidate.feature(0x40A3)
		hostFeature = candidate.feature(0x1814)
		platformFeature = candidate.feature(0x4531)
		held.removeAll()
		candidate.onNotification = { [weak self] frame in self?.notification(frame) }
		link = candidate
		discoverKeys()
		for cid in captured { if let reprog { _ = setDivert(candidate, reprog, cid, on: true) } }
		readAll()
		log("\(name) connected (HID++ index \(candidate.index)), \(capturable.count) capturable keys")
		onConnection?(true, name)
	}

	private func lost() {
		guard let link else { return }
		link.close()
		self.link = nil
		for cid in held { onKey?(Self.keys[cid] ?? "", false) }   // never leave a key "held" for the script
		held.removeAll()
		battery = nil; backlight = nil; fnInverted = nil; hosts = nil; platform = nil; capturable = []
		log("\(name) lost")
		onConnection?(false, name)
	}

	private func tick() {
		ticks += 1
		guard let link else { connect(); return }
		if let reprog { for cid in captured { _ = setDivert(link, reprog, cid, on: true) } }   // diverts are volatile: keep them applied
		if ticks % 12 == 0 { readBattery() }
		readFn()   // Fn+Esc toggles inside the keyboard and may not announce it, so look every tick
		if ticks % 3 == 0 { readBacklight(); readHosts(); readPlatform() }
	}

	private func readAll() { readBattery(); readBacklight(); readHosts(); readFn(); readPlatform() }

	private func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<Keyboard, T?>, _ value: T?, _ kind: String) {
		guard let value, value != self[keyPath: keyPath] else { return }
		self[keyPath: keyPath] = value
		onSetting?(kind)
	}

	// MARK: keys (REPROG_V4)

	/// Which of the keys we know by name this keyboard says can be diverted (flag 0x20 of the control's first flags byte).
	private func discoverKeys() {
		guard let link, let reprog, let n = link.request(reprog, 0), n.count > 3 else { return }
		var names: [String] = []
		for i in 0..<Int(n[3]) {
			guard let r = link.request(reprog, 1, [UInt8(i)]), r.count > 8 else { continue }
			let cid = UInt16(r[3]) << 8 | UInt16(r[4])
			if let key = Self.keys[cid], r[7] & 0x20 != 0 { names.append(key) }
		}
		capturable = names.sorted()
		onSetting?("keys")
	}

	/// REPROG_V4 setCidReporting: flags 0x01 divert, 0x02 "divert is being set".
	private func setDivert(_ link: Hidpp, _ reprog: UInt8, _ cid: UInt16, on: Bool) -> Bool {
		let ok = link.request(reprog, 3, [UInt8(cid >> 8), UInt8(cid & 0xFF), on ? 0x03 : 0x02, 0, 0]) != nil
		if debug, let r = link.request(reprog, 2, [UInt8(cid >> 8), UInt8(cid & 0xFF)]) {
			log("divert \(Self.keys[cid] ?? "?") on=\(on) ok=\(ok) readback flags \(String(format: "%02x", r.count > 5 ? r[5] : 0)) raw \(r.map { String(format: "%02x", $0) }.joined(separator: " "))")
		}
		return ok
	}

	private func notification(_ frame: [UInt8]) {
		if debug { log("frame " + frame.map { String(format: "%02x", $0) }.joined(separator: " ")) }
		guard frame.count > 3 else { return }
		if let f = batteryFeature, frame[1] == f, frame[2] >> 4 == 0 { setBattery(Array(frame[3...])); return }
		if let f = backlightFeature, frame[1] == f { readBacklight(); return }
		if let f = fnFeature, frame[1] == f { readFn(); return }   // Fn+Esc: the keyboard may announce the new Fn lock state
		guard let reprog, frame[1] == reprog, frame[2] >> 4 == 0 else { return }
		var now = Set<UInt16>()
		var i = 3
		while i + 1 < frame.count {
			let cid = UInt16(frame[i]) << 8 | UInt16(frame[i + 1])
			if cid == 0 { break }
			now.insert(cid)
			i += 2
		}
		for cid in now.subtracting(held) { if let key = Self.keys[cid] { onKey?(key, true) } }
		for cid in held.subtracting(now) { if let key = Self.keys[cid] { onKey?(key, false) } }
		held = now
	}

	// MARK: battery (BATTERY_STATUS 0x1000: fn 0 -> [percent, next level, status])

	private func readBattery() {
		guard let link, let f = batteryFeature, let r = link.request(f, 0), r.count > 5 else { return }
		setBattery(Array(r[3...]))
	}

	private func setBattery(_ p: [UInt8]) {
		guard p.count > 2 else { return }
		let state: String
		switch p[2] {
		case 0: state = "discharging"
		case 1: state = "charging"
		case 2: state = "charging_final"
		case 3: state = "full"
		case 4: state = "charging_slow"
		default: state = "error"
		}
		set(\.battery, Battery(percent: Int(p[0]), state: state), "battery")
	}

	// MARK: backlight (BACKLIGHT2 0x1982: fn 0 read config, fn 1 WRITE config, fn 2 -> [level count])

	/// Read layout: enabled, options, supported, effects u16, level, dho u16, dhi u16, dpow u16.
	private func readBacklight() {
		guard let link, let f = backlightFeature, let r = link.request(f, 0), r.count > 14 else { return }
		let p = Array(r[3...])
		backlightRaw = p
		let levels = link.request(f, 2).map { Int($0[3]) } ?? 8
		set(\.backlight, Backlight(enabled: p[0] != 0, level: Int(p[5]), levels: levels), "backlight")
	}

	/// Changes only the fields given: the rest of the config is written back exactly as read.
	func setBacklight(enabled: Bool?, level: Int?) {
		guard let link, let f = backlightFeature, backlightRaw.count >= 12 else { return }
		let p = backlightRaw
		let on: UInt8 = enabled.map { $0 ? 1 : 0 } ?? p[0]
		let lvl = UInt8(min(max(level ?? Int(p[5]), 0), (backlight?.levels ?? 8) - 1))
		let bytes: [UInt8] = [on, p[1], 0xFF, lvl, p[6], p[7], p[8], p[9], p[10], p[11]]
		guard link.request(f, 1, bytes) != nil else { log("setBacklight failed"); return }
		readBacklight()
		onSetting?("backlight")   // confirm what was written even when the keyboard reports it back unchanged
	}

	// MARK: Fn-key inversion (K375S_FN_INVERSION 0x40A3: fn 0 [host] -> [host, state, …], fn 1 [host, state] writes)

	private func readFn() {
		guard let link, let f = fnFeature, let h = hosts, let r = link.request(f, 0, [UInt8(h.current)]), r.count > 4 else { return }
		set(\.fnInverted, r[4] != 0, "fn")
	}

	func setFnInverted(_ inverted: Bool) {
		guard let link, let f = fnFeature, let h = hosts else { return }
		guard link.request(f, 1, [UInt8(h.current), inverted ? 1 : 0]) != nil else { log("setFnInverted failed"); return }
		readFn()
	}

	// MARK: Easy-Switch (CHANGE_HOST 0x1814: fn 0 -> [count, current], fn 1 [index] switches)

	private func readHosts() {
		guard let link, let f = hostFeature, let r = link.request(f, 0), r.count > 4 else { return }
		set(\.hosts, Hosts(count: Int(r[3]), current: Int(r[4])), "hosts")
	}

	func switchHost(_ index: Int) {
		guard let link, let f = hostFeature, let h = hosts, (0..<h.count).contains(index), index != h.current else { return }
		log("switching to host \(index)")
		_ = link.request(f, 1, [UInt8(index)], timeout: 0.3)
	}

	// MARK: OS mode (MULTIPLATFORM 0x4531: fn 0 -> [flags, _, count, …, current at +6], fn 1 [i] -> [platform, _, os flags u16, …], fn 3 [0xFF, platform] sets)

	private func readPlatform() {
		guard let link, let f = platformFeature, let info = link.request(f, 0), info.count > 9 else { return }
		let count = Int(info[5])
		if platformChoices.isEmpty {
			for i in 0..<count {
				guard let d = link.request(f, 1, [UInt8(i)]), d.count > 6 else { continue }
				let flags = Int(d[5]) << 8 | Int(d[6])
				if debug { log("platform descriptor \(i) " + d.map { String(format: "%02x", $0) }.joined(separator: " ")) }
				if let os = Self.platforms.first(where: { flags & $0.bit != 0 }) { platformChoices.append((d[3], os.name)) }
			}
		}
		let current = info[9]
		if debug { log("platform info " + info.map { String(format: "%02x", $0) }.joined(separator: " ") + " choices " + platformChoices.map { "\($0.platform)=\($0.os)" }.joined(separator: ",")) }
		let os = platformChoices.first(where: { $0.platform == current })?.os ?? "unknown"
		// A keyboard just waking up can report its default (Windows) for a moment: believe a new value only when it is read twice running.
		if os != platform && os != pendingPlatform {
			pendingPlatform = os
			DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.readPlatform() }
			return
		}
		pendingPlatform = nil
		set(\.platform, os, "platform")
	}

	func setPlatform(_ os: String) {
		guard let link, let f = platformFeature, let choice = platformChoices.first(where: { $0.os == os }), platform != os else { return }
		guard link.request(f, 3, [0xFF, choice.platform]) != nil else { log("setPlatform failed"); return }
		readPlatform()
	}
}
