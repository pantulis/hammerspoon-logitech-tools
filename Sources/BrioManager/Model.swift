import Foundation
import SwiftUI

struct Limits { var min: Int; var max: Int; var step: Int; var standard: Int }

@MainActor
final class BrioModel: ObservableObject {
	static let shared = BrioModel()
	static let vendor = 0x046D
	static let product = 0x085E

	@Published private(set) var connected = false
	@Published private(set) var values: [String: Int] = [:]
	@Published private(set) var limits: [String: Limits] = [:]
	@Published private(set) var presets: [String: [String: Int]] = [:]
	var trace: [String] = []
	@Published private(set) var isCentering = false
	@Published private(set) var centeringMessage: String?
	@Published var rememberSettings: Bool { didSet { defaults.set(rememberSettings, forKey: "remember") } }

	private var device: UVCDevice?
	private var timer: Timer?
	private var lastApplied: [String: Int] = [:]
	private let defaults = UserDefaults.standard

	init() {
		rememberSettings = defaults.object(forKey: "remember") as? Bool ?? true
		lastApplied = (defaults.dictionary(forKey: "lastApplied") as? [String: Int]) ?? [:]
		presets = (defaults.dictionary(forKey: "presets") as? [String: [String: Int]]) ?? [:]
	}

	func start() {
		poll()
		timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.poll() } }
	}

	var supported: [Control] { Catalog.all.filter { limits[$0.id] != nil } }

	// MARK: connection

	private func poll() {
		if let device {
			// A cheap read doubles as the "still plugged in?" check.
			if device.get(0x86, selector: 2, unit: device.processingUnit, length: 1) == nil { drop() }
			return
		}
		guard let found = UVCDevice(vendor: Self.vendor, product: Self.product) else { return }
		device = found
		readEverything()
		connected = true
		if rememberSettings { apply(lastApplied) }
	}

	private func drop() {
		device = nil
		connected = false
		values = [:]
		limits = [:]
	}

	private func raw(_ control: Control, _ request: UInt8) -> [UInt8]? {
		guard let device else { return nil }
		let unit = control.unit == .camera ? device.cameraUnit : device.processingUnit
		return device.get(request, selector: control.selector, unit: unit, length: control.length)
	}

	/// Splits a raw control payload into this control's own value (the 8-byte pan/tilt control holds two).
	private func number(_ control: Control, _ bytes: [UInt8]) -> Int {
		if let part = control.part { return littleEndian(Array(bytes[(part * 4)..<(part * 4 + 4)]), signed: true) }
		return littleEndian(bytes, signed: control.signed)
	}

	private func readEverything() {
		var newValues: [String: Int] = [:], newLimits: [String: Limits] = [:]
		for control in Catalog.all {
			guard let current = raw(control, 0x81), current.count == control.length else { continue }
			newValues[control.id] = number(control, current)
			func read(_ request: UInt8) -> Int? { raw(control, request).map { number(control, $0) } }
			switch control.kind {
			case .slider:
				guard let low = read(0x82), let high = read(0x83), high > low else { newValues[control.id] = nil; continue }
				newLimits[control.id] = Limits(min: low, max: high, step: max(read(0x84) ?? 1, 1), standard: read(0x87) ?? low)
			case .toggle, .menu:
				newLimits[control.id] = Limits(min: 0, max: 1, step: 1, standard: read(0x87) ?? newValues[control.id]!)
			}
		}
		values = newValues
		limits = newLimits
	}

	// MARK: changing

	func value(_ id: String) -> Int { values[id] ?? 0 }

	func isEnabled(_ control: Control) -> Bool {
		guard let rule = control.enabledWhen, let master = values[rule.id] else { return true }
		return rule.test(master)
	}

	@discardableResult
	func set(_ id: String, _ requested: Int, remember: Bool = true) -> Bool {
		guard let control = Catalog.all.first(where: { $0.id == id }), let device, let range = limits[id] else { return false }
		var target = requested
		if case .slider = control.kind {
			target = min(max(requested, range.min), range.max)
			if range.step > 1 { target = range.min + (target - range.min) / range.step * range.step }
		}
		let unit = control.unit == .camera ? device.cameraUnit : device.processingUnit
		let payload: [UInt8]
		if let part = control.part {
			let other = Catalog.all.first { $0.selector == control.selector && $0.part == 1 - part }!
			let pair = part == 0 ? [target, value(other.id)] : [value(other.id), target]
			payload = pair.flatMap { littleEndianBytes($0, count: 4) }
		} else {
			payload = littleEndianBytes(target, count: control.length)
		}
		guard device.set(selector: control.selector, unit: unit, data: payload) else { return false }
		values[id] = target
		if remember { lastApplied[id] = target; defaults.set(lastApplied, forKey: "lastApplied") }
		// A mode switch can change what the camera reports for the dependent controls.
		if Catalog.applyFirst.contains(id) { refreshDependents(of: id) }
		return true
	}

	private func refreshDependents(of id: String) {
		for control in Catalog.all where control.enabledWhen?.id == id {
			if let current = raw(control, 0x81), current.count == control.length { values[control.id] = number(control, current) }
		}
	}

	func reset(_ id: String) {
		if let range = limits[id] { set(id, range.standard) }
	}

	func resetAll() {
		apply(limits.mapValues { $0.standard })
	}

	private func apply(_ settings: [String: Int]) {
		let order = Catalog.applyFirst + Catalog.all.map(\.id).filter { !Catalog.applyFirst.contains($0) }
		for id in order { if let v = settings[id], limits[id] != nil { set(id, v) } }
	}

	// MARK: centering on the face

	/// Moves pan and tilt until the face found in the live picture is in the middle of it. The picture's response to pan/tilt isn't
	/// known in advance (direction, size), so each axis is first nudged a little to measure it, then corrected in a short loop.
	func centerOnFace() async {
		guard !isCentering else { return }
		guard connected else { centeringMessage = "Camera not connected."; return }
		isCentering = true
		defer { isCentering = false }
		guard value("zoom_abs") > Catalog.minZoom else { centeringMessage = "Zoom in first: pan and tilt only move the picture when zoomed."; return }
		guard var face = await FaceFinder.faceCenter() else { centeringMessage = "No face found. Is the preview on and your face in view?"; return }
		for (id, axis) in [("pan", 0), ("tilt", 1)] {
			guard let range = limits[id] else { continue }
			func coordinate(_ p: CGPoint) -> Double { axis == 0 ? p.x : p.y }
			func snap(_ v: Int) -> Int { min(max(range.min + Int((Double(v - range.min) / Double(range.step)).rounded()) * range.step, range.min), range.max) }
			let start = value(id)
			let probeStep = range.step * 2
			let probe = start + probeStep <= range.max ? start + probeStep : start - probeStep
			guard set(id, probe, remember: false) else { centeringMessage = "Couldn't move \(id)."; return }
			try? await Task.sleep(nanoseconds: 600_000_000)
			guard let moved = await FaceFinder.faceCenter() else { centeringMessage = "Lost the face while measuring \(id)."; return }
			let slope = (coordinate(moved) - coordinate(face)) / Double(probe - start)   // picture shift per unit of pan/tilt
			trace.append("\(id): start \(start) probe \(probe) face \(face) moved \(moved) slope \(slope)")
			guard abs(slope) * Double(probeStep) > 0.003 else { centeringMessage = "\(id.capitalized) didn't move the picture (zoom in more?)."; return }
			face = moved
			for _ in 0..<3 {
				let error = 0.5 - coordinate(face)
				if abs(error) < 0.02 { break }
				let next = snap(value(id) + Int((error / slope).rounded()))
				trace.append("\(id): error \(error) current \(value(id)) next \(next)")
				if next == value(id) { break }
				guard set(id, next) else { break }
				try? await Task.sleep(nanoseconds: 600_000_000)
				guard let again = await FaceFinder.faceCenter() else { centeringMessage = "Lost the face while centering."; return }
				face = again
			}
		}
		let off = max(abs(face.x - 0.5), abs(face.y - 0.5))
		centeringMessage = off < 0.04 ? "Centered on your face." : "Got as close as the pan/tilt steps allow (\(Int((off * 100).rounded()))% off-center)."
	}

	// MARK: presets

	func savePreset(_ name: String) {
		let trimmed = name.trimmingCharacters(in: .whitespaces)
		guard !trimmed.isEmpty else { return }
		presets[trimmed] = values
		defaults.set(presets, forKey: "presets")
	}

	func loadPreset(_ name: String) { if let preset = presets[name] { apply(preset) } }

	func deletePreset(_ name: String) {
		presets[name] = nil
		defaults.set(presets, forKey: "presets")
	}
}
