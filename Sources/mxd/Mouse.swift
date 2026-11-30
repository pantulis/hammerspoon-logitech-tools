import AppKit
import IOKit.hid

/// Wheel behaviour (HID++ SMART_SHIFT_ENHANCED 0x2111). mode: "auto" (ratchet that frees up when spun fast), "ratchet", "freespin".
struct SmartShift: Equatable { let mode: String; let threshold: Int; let force: Int }
/// HAPTIC (0x19B0) state; level is on the mouse's 0-100 scale.
struct Haptics: Equatable { let enabled: Bool; let level: Int }
/// FORCE_SENSING (0x19C0): how hard the Actions Ring has to be pressed.
struct Force: Equatable { let value: Int; let min: Int; let max: Int; let standard: Int }
/// Wheel directions as the mouse itself reports them (before macOS applies its own setting).
struct Wheel: Equatable { let invert: Bool; let thumbInvert: Bool }
/// CHANGE_HOST (0x1814): the Easy-Switch channels.
struct Hosts: Equatable { let count: Int; let current: Int }

/// Sensor resolution and what the mouse supports.
struct Dpi: Equatable { let dpi: Int; let defaultDpi: Int; let min: Int; let max: Int; let step: Int }

/// HID++ UNIFIED_BATTERY (0x1004) status.
struct Battery: Equatable {
	var percent: Int
	var state: String        // discharging | charging | charging_final | charging_slow | full | error
	var level: String        // critical | low | good | full: the mouse's own coarse bucket
	var charging: Bool { ["charging", "charging_final", "charging_slow"].contains(state) }

	/// Payload of getStatus / the broadcast event: [state of charge %, level bits, charging status, external power].
	init?(payload p: [UInt8]) {
		guard p.count >= 3, p[0] <= 100 else { return nil }
		percent = Int(p[0])
		level = p[1] & 0x08 != 0 ? "full" : p[1] & 0x04 != 0 ? "good" : p[1] & 0x02 != 0 ? "low" : "critical"
		switch p[2] {
		case 0: state = "discharging"
		case 1: state = "charging"
		case 2: state = "charging_final"
		case 3: state = "full"
		case 4: state = "charging_slow"
		default: state = "error"
		}
	}
}

/// Finds the MX Master by name, takes over its special buttons (HID++ REPROG_V4 "divert") and reports presses; can play a haptic
/// pulse. Diverts are volatile, so a health check re-applies them when the mouse slept or reconnected, and they are always
/// removed on exit so the buttons are never left dead.
final class Mouse {
	/// Control IDs we take over.
	static let buttons: [UInt16: String] = [0x00C3: "gesture", 0x01A0: "actions_ring"]
	/// Buttons the script can ask to see temporarily ("capture"); diverting one stops its normal job (Mode shift toggles the wheel's
	/// ratchet), so they are only diverted while captured.
	static let optional: [UInt16: String] = [0x00C4: "mode_shift"]
	/// Everything else stays an ordinary mouse button; anything another program left diverted is handed back to macOS.
	static let released: [UInt16] = [0x0052, 0x0053, 0x0056, 0x00C4]
	static func name(of cid: UInt16) -> String? { buttons[cid] ?? optional[cid] }

	var onButton: ((String, Bool) -> Void)?
	var onConnection: ((Bool, String) -> Void)?
	var onBattery: ((Battery) -> Void)?
	var onDpi: ((Dpi) -> Void)?
	private(set) var battery: Battery?
	var debug = false
	var isConnected: Bool { link != nil }
	private(set) var name = ""

	private let wanted: String
	private var link: Hidpp?
	private var reprog: UInt8 = 0
	private var haptic: UInt8?
	private var batteryFeature: UInt8?
	private var dpiFeature: UInt8?
	private var smartShiftFeature: UInt8?
	private var forceFeature: UInt8?
	private var wheelFeature: UInt8?
	private var thumbFeature: UInt8?
	private var hostFeature: UInt8?
	private(set) var smartShift: SmartShift?
	private(set) var haptics: Haptics?
	private(set) var force: Force?
	private(set) var wheel: Wheel?
	private(set) var hosts: Hosts?
	var onSetting: ((String) -> Void)?   // "smartshift" | "haptics" | "force" | "wheel" | "hosts": that setting changed
	private(set) var dpi: Dpi?
	private var ticks = 0
	private var held = Set<UInt16>()
	private var captured = Set<UInt16>()
	private var searching = false
	private var manager: IOHIDManager?
	private var timer: Timer?

	init(name: String) { wanted = name }

	func start() {
		let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
		IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
		let context = Unmanaged.passUnretained(self).toOpaque()
		IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, _ in
			Unmanaged<Mouse>.fromOpaque(context!).takeUnretainedValue().changed()
		}, context)
		IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
			Unmanaged<Mouse>.fromOpaque(context!).takeUnretainedValue().changed()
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

	/// Removes the diverts and lets go of the device.
	func stop() {
		timer?.invalidate()
		if let link {
			for cid in Set(Self.buttons.keys).union(captured) { _ = setDivert(link, cid, on: false) }
			link.close()
		}
		link = nil
	}

	/// Start or stop reporting an optional button (by name). Remembered across reconnects until released.
	func capture(_ name: String, _ on: Bool) {
		guard let cid = Self.optional.first(where: { $0.value == name })?.key else { return }
		if on { captured.insert(cid) } else { captured.remove(cid) }
		if let link { _ = setDivert(link, cid, on: on) }
	}

	func pulse(_ waveform: UInt8) {
		guard let link, let haptic else { return }
		_ = link.request(haptic, 4, [waveform], timeout: 0.3)
	}

	// MARK: connection

	private func changed() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.connect() } }

	private func connect() {
		guard link == nil, !searching else { return }
		searching = true
		defer { searching = false }
		let devices = (manager.flatMap { IOHIDManagerCopyDevices($0) as? Set<IOHIDDevice> } ?? []).sorted { ($0.hashValue) < ($1.hashValue) }
		for device in devices {
			guard let page = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int, page >= 0xFF00 else { continue }
			let candidate = Hidpp(device)
			guard candidate.open() else { continue }
			for index in [0xFF, 1, 2, 3, 4, 5, 6] as [UInt8] {
				candidate.index = index
				guard candidate.feature(0x0000, timeout: 0.2) != nil || candidate.request(0x00, 1, timeout: 0.2) != nil,
				      let found = candidate.deviceName(), found.contains(wanted),
				      let reprog = candidate.feature(0x1B04) else { continue }
				adopt(candidate, name: found, reprog: reprog)
				return
			}
			candidate.close()
		}
	}

	private func adopt(_ candidate: Hidpp, name: String, reprog: UInt8) {
		self.name = name
		self.reprog = reprog
		haptic = candidate.feature(0x19B0)
		batteryFeature = candidate.feature(0x1004)
		dpiFeature = candidate.feature(0x2201)
		log("DPI features: 0x2201 \(dpiFeature.map(String.init) ?? "absent"), 0x2202 \(candidate.feature(0x2202).map(String.init) ?? "absent")")
		held.removeAll()
		candidate.onNotification = { [weak self] frame in self?.notification(frame) }
		link = candidate
		divertAll()
		refreshBattery()
		loadDpi()
		smartShiftFeature = candidate.feature(0x2111)
		forceFeature = candidate.feature(0x19C0)
		wheelFeature = candidate.feature(0x2121)
		thumbFeature = candidate.feature(0x2150)
		hostFeature = candidate.feature(0x1814)
		loadSettings()
		log("\(name) connected (HID++ index \(candidate.index)), haptics \(haptic == nil ? "absent" : "available")")
		onConnection?(true, name)
	}

	private func lost() {
		guard let link else { return }
		link.close()
		self.link = nil
		for cid in held { onButton?(Self.name(of: cid) ?? "", false) }   // never leave a button "held" for the script
		held.removeAll()
		battery = nil
		dpi = nil
		smartShift = nil; haptics = nil; force = nil; wheel = nil; hosts = nil
		log("\(name) lost")
		onConnection?(false, name)
	}

	// MARK: diverting

	/// REPROG_V4 setCidReporting flags: 0x01 divert, 0x02 "divert is being set", 0x10 raw pointer motion, 0x20 "raw motion is being set".
	/// Raw motion is always switched off: it would stream pointer deltas while a button is held and we only need the button.
	private func setDivert(_ link: Hidpp, _ cid: UInt16, on: Bool) -> Bool {
		link.request(reprog, 3, [UInt8(cid >> 8), UInt8(cid & 0xFF), on ? 0x23 : 0x22, 0, 0]) != nil
	}

	private func isDiverted(_ link: Hidpp, _ cid: UInt16) -> Bool? {
		guard let r = link.request(reprog, 2, [UInt8(cid >> 8), UInt8(cid & 0xFF)]), r.count > 5 else { return nil }
		return r[5] & 0x01 != 0
	}

	private func divertAll() {
		guard let link else { return }
		for cid in Self.buttons.keys where !setDivert(link, cid, on: true) { log(String(format: "could not divert 0x%04X", cid)) }
		for cid in captured { _ = setDivert(link, cid, on: true) }
		for cid in Self.released where !captured.contains(cid) { _ = setDivert(link, cid, on: false) }
	}

	/// Every few seconds: if the mouse stopped answering it slept or left (reconnect later); if it answers but forgot the
	/// diverts (it reconnected on its own) apply them again.
	private func tick() {
		ticks += 1
		if link != nil, ticks % 12 == 0 { refreshBattery() }   // the mouse broadcasts changes; this is only a backstop
		if link != nil, ticks % 3 == 0 { readDpi() }
		if link != nil { readSmartShift() }                       // Mode shift flips ratchet / free-spin on the mouse itself
		if link != nil, ticks % 3 == 0 { readHaptics(); readWheel(); readHosts() }              // DPI changes made with the mouse's own button
		if let link {
			guard let state = isDiverted(link, 0x00C3) else { lost(); return }
			if !state { log("diverts were reset, applying them again"); divertAll() }
		} else {
			connect()
		}
	}

	/// Reads the battery and reports it when it changed.
	func refreshBattery() {
		guard let link, let feature = batteryFeature, let r = link.request(feature, 1), r.count > 5 else { return }
		update(Battery(payload: Array(r[3...])))
	}

	/// ADJUSTABLE_DPI (0x2201): sensor 0 only (the MX Master has one). Reads the supported range and the current value.
	private func loadDpi() {
		guard let link, let feature = dpiFeature, let list = link.request(feature, 1, [0]), list.count > 5 else { return }
		var values: [Int] = []
		var step = 0
		var i = 4   // r = [device, feature, fn, sensor, values…]
		while i + 1 < list.count {
			let v = Int(list[i]) << 8 | Int(list[i + 1])
			if v == 0 { break }
			if v >= 0xE000 { step = v & 0x1FFF } else { values.append(v) }
			i += 2
		}
		guard let low = values.first, let high = values.last else { return }
		if debug { log("dpi list raw: \(list.map { String(format: "%02x", $0) }.joined(separator: " "))") }
		range = (low, high, step == 0 ? 50 : step)
		readDpi()
	}

	private var range = (min: 200, max: 8000, step: 50)

	private func readDpi() {
		guard let link, let feature = dpiFeature, let r = link.request(feature, 2, [0]), r.count > 6 else { return }
		let current = Int(r[4]) << 8 | Int(r[5])
		let standard = Int(r[6]) << 8 | Int(r[7 < r.count ? 7 : 6])
		let new = Dpi(dpi: current, defaultDpi: standard, min: range.min, max: range.max, step: range.step)
		if new != dpi { dpi = new; onDpi?(new) }
	}

	/// Sets the sensor resolution (clamped and snapped to what the mouse supports). Not persistent across mouse resets by design:
	/// the script re-applies its choice on every connect.
	func setDpi(_ value: Int) {
		guard let link, let feature = dpiFeature else { return }
		let snapped = min(range.max, max(range.min, range.min + Int((Double(value - range.min) / Double(range.step)).rounded()) * range.step))
		guard link.request(feature, 3, [0, UInt8(snapped >> 8), UInt8(snapped & 0xFF)]) != nil else { log("setDpi \(snapped) failed"); return }
		readDpi()
	}

	// MARK: wheel, haptics, force, hosts

	private var thumbInvertSeen = false
	private var rememberedThreshold = 25

	private func loadSettings() {
		readSmartShift(); readHaptics(); readForce(); readWheel(); readHosts()
	}

	private func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<Mouse, T?>, _ value: T?, _ kind: String) {
		guard let value, value != self[keyPath: keyPath] else { return }
		self[keyPath: keyPath] = value
		onSetting?(kind)
	}

	/// SMART_SHIFT_ENHANCED: read fn 1, write fn 2, both [mode, autoDisengage, force]. mode 1 free-spin, 2 ratchet;
	/// autoDisengage 1-50 turns the automatic switch on, 0xFF means "always ratchet".
	private func readSmartShift() {
		guard let link, let f = smartShiftFeature, let r = link.request(f, 1), r.count > 5 else { return }
		let mode = r[3], auto = Int(r[4]), strength = Int(r[5])
		if (1...50).contains(auto) { rememberedThreshold = auto }
		let value: SmartShift
		if mode == 0x01 { value = SmartShift(mode: "freespin", threshold: rememberedThreshold, force: strength) }
		else if (1...50).contains(auto) { value = SmartShift(mode: "auto", threshold: auto, force: strength) }
		else { value = SmartShift(mode: "ratchet", threshold: rememberedThreshold, force: strength) }
		set(\.smartShift, value, "smartshift")
	}

	func setSmartShift(mode: String?, threshold: Int?, force: Int?) {
		guard let link, let f = smartShiftFeature else { return }
		let current = smartShift ?? SmartShift(mode: "auto", threshold: 25, force: 50)
		let chosen = mode ?? current.mode
		let level = min(50, max(1, threshold ?? current.threshold))
		let strength = UInt8(min(100, max(1, force ?? current.force)))
		rememberedThreshold = level
		let bytes: [UInt8]
		switch chosen {
		case "freespin": bytes = [0x01, 0x00, strength]
		case "ratchet": bytes = [0x02, 0xFF, strength]
		default: bytes = [0x02, UInt8(level), strength]
		}
		guard link.request(f, 2, bytes) != nil else { log("setSmartShift failed"); return }
		readSmartShift()
	}

	/// HAPTIC: state read fn 1, write fn 2, both [enabled bit0, level 0-100].
	private func readHaptics() {
		guard let link, let f = haptic, let r = link.request(f, 1), r.count > 4 else { return }
		set(\.haptics, Haptics(enabled: r[3] & 0x01 != 0, level: Int(r[4])), "haptics")
	}

	func setHaptics(enabled: Bool?, level: Int?) {
		guard let link, let f = haptic else { return }
		let current = haptics ?? Haptics(enabled: true, level: 50)
		let on = enabled ?? current.enabled
		let strength = UInt8(min(100, max(0, level ?? current.level)))
		guard link.request(f, 2, [on ? 0x01 : 0x00, strength]) != nil else { log("setHaptics failed"); return }
		readHaptics()
	}

	/// FORCE_SENSING: fn 0 count, fn 1 [sensor] -> [changeable u16, default u16, max u16, min u16], fn 2 [sensor] -> [current u16], fn 3 write.
	private func readForce() {
		guard let link, let f = forceFeature, let cfg = link.request(f, 1, [0]), cfg.count > 10,
		      let cur = link.request(f, 2, [0]), cur.count > 4 else { return }
		let u16 = { (r: [UInt8], at: Int) in Int(r[at]) << 8 | Int(r[at + 1]) }
		set(\.force, Force(value: u16(cur, 3), min: u16(cfg, 9), max: u16(cfg, 7), standard: u16(cfg, 5)), "force")
	}

	func setForce(_ value: Int) {
		guard let link, let f = forceFeature, let range = force else { return }
		let v = min(range.max, max(range.min, value))
		guard link.request(f, 3, [0, UInt8(v >> 8), UInt8(v & 0xFF)]) != nil else { log("setForce failed"); return }
		readForce()
	}

	/// Wheel direction inside the mouse. HIRES_WHEEL_ENHANCED (0x2121): mode byte, read fn 1, write fn 2; bit0 reporting target,
	/// bit1 resolution, bit2 invert. Only the invert bit is ever changed (read-modify-write) so the resolution bit stays as found.
	/// THUMBWHEEL (0x2150): write fn 2 [reporting mode 0, invert].
	private func readWheel() {
		guard let link else { return }
		var vertical = wheel?.invert ?? false
		if let f = wheelFeature, let r = link.request(f, 1), r.count > 3 { vertical = r[3] & 0x04 != 0 }
		var thumb = wheel?.thumbInvert ?? false
		if let f = thumbFeature, let r = link.request(f, 1), r.count > 4, !thumbInvertSeen { thumb = r[4] & 0x01 != 0; thumbInvertSeen = true }
		guard wheelFeature != nil || thumbFeature != nil else { return }
		set(\.wheel, Wheel(invert: vertical, thumbInvert: thumb), "wheel")
	}

	func setWheel(invert: Bool?, thumbInvert: Bool?) {
		guard let link else { return }
		if let invert, let f = wheelFeature, let r = link.request(f, 1), r.count > 3 {
			let target = (r[3] & ~(0x01 | 0x04)) | (invert ? 0x04 : 0x00)
			if target != r[3] { if link.request(f, 2, [target]) == nil { log("setWheel invert failed") } }
		}
		if let thumbInvert, let f = thumbFeature {
			if link.request(f, 2, [0x00, thumbInvert ? 0x01 : 0x00]) == nil { log("setWheel thumb failed") }
			else { thumbInvertSeen = true; wheel = Wheel(invert: wheel?.invert ?? false, thumbInvert: thumbInvert) }
		}
		readWheel()
		if thumbInvert != nil { onSetting?("wheel") }   // the thumb wheel can't be read back, so always confirm what was written
	}

	/// CHANGE_HOST: fn 0 -> [host count, current host], fn 1 [index] switches the mouse to that Easy-Switch channel (it leaves this Mac).
	private func readHosts() {
		guard let link, let f = hostFeature, let r = link.request(f, 0), r.count > 4 else { return }
		set(\.hosts, Hosts(count: Int(r[3]), current: Int(r[4])), "hosts")
	}

	func switchHost(_ index: Int) {
		guard let link, let f = hostFeature, let h = hosts, (0..<h.count).contains(index), index != h.current else { return }
		log("switching to host \(index)")
		_ = link.request(f, 1, [UInt8(index)], timeout: 0.3)
	}

	private func update(_ new: Battery?) {
		guard let new, new != battery else { return }
		battery = new
		onBattery?(new)
	}

	private func notification(_ frame: [UInt8]) {
		if let feature = batteryFeature, frame.count > 5, frame[1] == feature, frame[2] >> 4 == 0 {
			update(Battery(payload: Array(frame[3...])))   // statusBroadcastEvent
			return
		}
		if debug { log("frame " + frame.map { String(format: "%02x", $0) }.joined(separator: " ")) }
		guard frame.count > 3, frame[1] == reprog, frame[2] >> 4 == 0 else { return }
		var now = Set<UInt16>()
		var i = 3
		while i + 1 < frame.count {
			let cid = UInt16(frame[i]) << 8 | UInt16(frame[i + 1])
			if cid == 0 { break }
			now.insert(cid)
			i += 2
		}
		for cid in now.subtracting(held) { if let name = Self.name(of: cid) { onButton?(name, true) } }
		for cid in held.subtracting(now) { if let name = Self.name(of: cid) { onButton?(name, false) } }
		held = now
	}
}
