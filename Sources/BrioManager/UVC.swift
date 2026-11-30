import Foundation
import IOKit
import IOUSBHost

/// Talks USB Video Class control requests to a camera without touching its video stream, so it works while another app is
/// using the camera. Finds the Camera Terminal and Processing Unit from the configuration descriptor.
final class UVCDevice {
	private let device: IOUSBHostDevice
	private var videoInterface: UInt8 = 0
	private(set) var cameraUnit: UInt8 = 0
	private(set) var processingUnit: UInt8 = 0

	init?(vendor: Int, product: Int) {
		let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
		match["idVendor"] = vendor
		match["idProduct"] = product
		let service = IOServiceGetMatchingService(kIOMainPortDefault, match)
		guard service != 0 else { return nil }
		defer { IOObjectRelease(service) }
		guard let opened = try? IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil),
			let descriptor = opened.configurationDescriptor else { return nil }
		device = opened
		let total = Int(descriptor.pointee.wTotalLength)
		let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(descriptor).assumingMemoryBound(to: UInt8.self), count: total))
		var i = 0
		var inVideoControl = false
		while i + 2 <= bytes.count {
			let length = Int(bytes[i]), type = bytes[i + 1]
			if length == 0 { break }
			let d = Array(bytes[i..<min(i + length, bytes.count)])
			if type == 0x04, d.count > 6 {
				inVideoControl = d[5] == 0x0E && d[6] == 0x01
				if inVideoControl { videoInterface = d[2] }
			} else if type == 0x24, inVideoControl, d.count > 5 {
				if d[2] == 0x02, d[4] == 0x01, d[5] == 0x02 { cameraUnit = d[3] }   // input terminal, ITT_CAMERA
				if d[2] == 0x05 { processingUnit = d[3] }
			}
			i += length
		}
		if cameraUnit == 0 && processingUnit == 0 { return nil }
	}

	private func transfer(_ type: UInt8, _ request: UInt8, _ selector: UInt8, _ unit: UInt8, _ data: [UInt8], length: Int) -> [UInt8]? {
		guard let buffer = NSMutableData(length: max(length, 1)) else { return nil }
		data.withUnsafeBytes { if !data.isEmpty { buffer.replaceBytes(in: NSRange(location: 0, length: data.count), withBytes: $0.baseAddress!) } }
		let setup = IOUSBDeviceRequest(bmRequestType: type, bRequest: request, wValue: UInt16(selector) << 8,
			wIndex: UInt16(unit) << 8 | UInt16(videoInterface), wLength: UInt16(length))
		var transferred = 0
		do { try device.__send(setup, data: buffer, bytesTransferred: &transferred, completionTimeout: 0.5) } catch { return nil }
		return Array(UnsafeBufferPointer(start: buffer.bytes.assumingMemoryBound(to: UInt8.self), count: transferred))
	}

	/// request: 0x81 current, 0x82 min, 0x83 max, 0x84 step, 0x86 capabilities, 0x87 default
	func get(_ request: UInt8, selector: UInt8, unit: UInt8, length: Int) -> [UInt8]? {
		transfer(0xA1, request, selector, unit, [], length: length)
	}

	@discardableResult
	func set(selector: UInt8, unit: UInt8, data: [UInt8]) -> Bool {
		transfer(0x21, 0x01, selector, unit, data, length: data.count) != nil
	}
}

func littleEndian(_ bytes: [UInt8], signed: Bool) -> Int {
	var value = 0
	for (k, b) in bytes.enumerated() { value |= Int(b) << (8 * k) }
	let bits = bytes.count * 8
	return signed && bits > 0 && value >= 1 << (bits - 1) ? value - (1 << bits) : value
}

func littleEndianBytes(_ value: Int, count: Int) -> [UInt8] {
	(0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}
