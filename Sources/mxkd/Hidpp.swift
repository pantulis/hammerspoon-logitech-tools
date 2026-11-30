import Foundation
import IOKit.hid

/// One HID interface of a Logitech receiver (or Bluetooth mouse) speaking HID++ 2.0: long reports in and out, requests matched to
/// their replies, everything else (button notifications) handed to `onNotification`.
final class Hidpp {
	static let software: UInt8 = 0x0A
	let ref: IOHIDDevice
	var index: UInt8 = 0xFF            // device index: 0xFF over Bluetooth, 1…6 for the slot behind a Bolt/Unifying receiver
	var onNotification: (([UInt8]) -> Void)?

	private let inbuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
	private var isOpen = false
	private var waiting: (feature: UInt8, fn: UInt8)?
	private var reply: [UInt8]?
	private var failed = false
	private var swallow: (feature: UInt8, byte: UInt8)?   // a reply just consumed: its duplicate must not answer the next request

	init(_ ref: IOHIDDevice) { self.ref = ref }
	deinit { inbuf.deallocate() }

	/// Non-exclusive, so the pointer and the system keep working while we listen.
	func open() -> Bool {
		guard IOHIDDeviceOpen(ref, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return false }
		isOpen = true
		IOHIDDeviceRegisterInputReportCallback(ref, inbuf, 64, { context, _, _, _, _, report, length in
			Unmanaged<Hidpp>.fromOpaque(context!).takeUnretainedValue().receive(Array(UnsafeBufferPointer(start: report, count: length)))
		}, Unmanaged.passUnretained(self).toOpaque())
		IOHIDDeviceScheduleWithRunLoop(ref, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
		return true
	}

	func close() {
		guard isOpen else { return }
		isOpen = false
		IOHIDDeviceRegisterInputReportCallback(ref, inbuf, 64, nil, nil)
		IOHIDDeviceUnscheduleFromRunLoop(ref, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
		IOHIDDeviceClose(ref, IOOptionBits(kIOHIDOptionsTypeNone))
	}

	/// [device, feature, (function<<4)|software, params…] without the report ID.
	private func normalize(_ frame: [UInt8]) -> [UInt8] { (frame.first == 0x10 || frame.first == 0x11) ? Array(frame.dropFirst()) : frame }

	private func receive(_ raw: [UInt8]) {
		let frame = normalize(raw)
		if let swallow, frame.count >= 4, frame[1] == swallow.feature, frame[2] == swallow.byte { return }
		if let waiting, frame.count >= 4 {
			if frame[1] == waiting.feature, frame[2] == (waiting.fn << 4) | Self.software { reply = frame; return }
			if frame.count >= 5, frame[1] == 0xFF, frame[2] == waiting.feature { failed = true; return }
		}
		onNotification?(frame)
	}

	/// Sends a request and waits for its reply, letting the run loop (and so other notifications) run meanwhile.
	func request(_ feature: UInt8, _ fn: UInt8, _ params: [UInt8] = [], timeout: Double = 0.5) -> [UInt8]? {
		guard isOpen else { return nil }
		var out: [UInt8] = [0x11, index, feature, (fn << 4) | Self.software] + params
		out += [UInt8](repeating: 0, count: max(0, 20 - out.count))
		waiting = (feature, fn)
		reply = nil
		failed = false
		defer { waiting = nil }
		guard IOHIDDeviceSetReport(ref, kIOHIDReportTypeOutput, CFIndex(out[0]), out, out.count) == kIOReturnSuccess else { return nil }
		let deadline = Date().addingTimeInterval(timeout)
		while reply == nil, !failed, Date() < deadline { CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.01, false) }
		// Some receivers deliver a reply twice. Let the duplicate arrive and drop it, so it can't be taken for the next reply.
		if reply != nil {
			swallow = (feature, (fn << 4) | Self.software)
			let settle = Date().addingTimeInterval(0.02)
			while Date() < settle { CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.005, false) }
			swallow = nil
		}
		return reply
	}

	/// Index of a HID++ feature on this device (IRoot.getFeature), nil when absent or when nothing answers.
	func feature(_ id: UInt16, timeout: Double = 0.5) -> UInt8? {
		guard let r = request(0x00, 0, [UInt8(id >> 8), UInt8(id & 0xFF), 0], timeout: timeout), r.count > 3, r[3] != 0 else { return nil }
		return r[3]
	}

	func deviceName() -> String? {
		guard let f = feature(0x0005), let n = request(f, 0), n.count > 3 else { return nil }
		var bytes: [UInt8] = []
		while bytes.count < Int(n[3]), let r = request(f, 1, [UInt8(bytes.count)]) {
			let chunk = Array(r.dropFirst(3).prefix(Int(n[3]) - bytes.count).filter { $0 != 0 })
			if chunk.isEmpty { break }
			bytes += chunk
		}
		return String(decoding: bytes, as: UTF8.self)
	}
}
