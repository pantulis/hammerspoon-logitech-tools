import SwiftUI

@main
struct BrioManagerApp: App {
	@StateObject private var model = BrioModel.shared

	var body: some Scene {
		WindowGroup("Brio Manager") {
			ContentView()
				.environmentObject(model)
				.frame(minWidth: 860, minHeight: 560)
				.onAppear { model.start(); selfTest() }
		}
		.windowResizability(.contentMinSize)
		.defaultSize(width: 900, height: 780)
	}
}

/// Debug aid: BRIO_AUTOCENTER_LOG=<file> runs one centering pass at zoom x2 shortly after launch, writes the outcome to the file,
/// puts zoom/pan/tilt back and quits.
@MainActor func selfTest() {
	if let path = ProcessInfo.processInfo.environment["BRIO_FACE_PROBE"] {   // read-only: where the face and eyes are right now
		Task {
			try? await Task.sleep(nanoseconds: 6_000_000_000)
			let m = await FaceFinder.measure(frames: 5)
			try? "\(String(describing: m))\n".write(toFile: path, atomically: true, encoding: .utf8)
			NSApp.terminate(nil)
		}
		return
	}
	guard let path = ProcessInfo.processInfo.environment["BRIO_AUTOCENTER_LOG"] else { return }
	Task {
		let model = BrioModel.shared
		try? await Task.sleep(nanoseconds: 6_000_000_000)
		let before = ["zoom_abs", "pan", "tilt"].map { ($0, model.value($0)) }
		model.set("zoom_abs", 200, remember: false)
		model.set("pan", 0, remember: false); model.set("tilt", 0, remember: false)
		try? await Task.sleep(nanoseconds: 1_500_000_000)
		let off = await FaceFinder.faceCenter()
		await model.centerOnFace()
		let after = await FaceFinder.faceCenter()
		let report = "before centering: \(String(describing: off))\nresult: \(model.centeringMessage ?? "nil")\npan \(model.value("pan")) tilt \(model.value("tilt"))\nafter centering: \(String(describing: after))\n" + model.trace.joined(separator: "\n")
		try? report.write(toFile: path, atomically: true, encoding: .utf8)
		for (id, v) in before { model.set(id, v) }   // remembered too: centering saved its own pan/tilt
		NSApp.terminate(nil)
	}
}

struct ContentView: View {
	@EnvironmentObject var model: BrioModel
	@State private var showPreview = true
	@State private var newPresetName = ""
	@State private var askingName = false

	var body: some View {
		HStack(spacing: 0) {
			VStack(spacing: 0) {
				if showPreview {
					CameraPreview()
						.frame(minWidth: 420)
						.overlay(alignment: .center) { if !model.connected { Text("Brio not connected").foregroundStyle(.secondary) } }
					Divider()
				}
				framing
			}
			.frame(minWidth: 420)
			Divider()
			controls.frame(width: 400)
		}
		.toolbar {
			ToolbarItemGroup {
				Toggle(isOn: $showPreview) { Label("Preview", systemImage: "video") }.help("Show the live picture")
				Menu {
					ForEach(model.presets.keys.sorted(), id: \.self) { name in
						Button(name) { model.loadPreset(name) }
					}
					if !model.presets.isEmpty { Divider() }
					Button("Save current as…") { newPresetName = ""; askingName = true }
					Menu("Delete") { ForEach(model.presets.keys.sorted(), id: \.self) { name in Button(name, role: .destructive) { model.deletePreset(name) } } }
						.disabled(model.presets.isEmpty)
				} label: { Label("Presets", systemImage: "slider.horizontal.below.rectangle") }
				Button { model.resetAll() } label: { Label("Reset all", systemImage: "arrow.counterclockwise") }
					.help("Return every setting to the camera's default").disabled(!model.connected)
			}
		}
		.alert("Save preset", isPresented: $askingName) {
			TextField("Name", text: $newPresetName)
			Button("Save") { model.savePreset(newPresetName) }
			Button("Cancel", role: .cancel) {}
		}
	}

	/// Zoom, pan and tilt sit under the picture, so you can see the framing change while you adjust it.
	private var framing: some View {
		Form {
			Section("Framing") {
				ForEach(model.supported.filter { $0.group == "Framing" }) { ControlRow(control: $0) }
				HStack {
					Button { Task { await model.centerOnFace() } } label: { Label("Center on my face", systemImage: "face.dashed") }
						.disabled(model.isCentering || !showPreview)
						.help(showPreview ? "Pan and tilt so your face is in the middle of the picture" : "Turn the preview on first")
					if model.isCentering { ProgressView().controlSize(.small) }
					if let message = model.centeringMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
				}
			}
		}
		.formStyle(.grouped)
		.frame(height: 300)
		.disabled(!model.connected)
	}

	private var controls: some View {
		Form {
			Section {
				LabeledContent("Camera", value: model.connected ? "Logitech BRIO" : "not connected")
				Toggle("Re-apply my settings when the camera connects", isOn: $model.rememberSettings)
			}
			ForEach(Catalog.groups.filter { $0 != "Framing" }, id: \.self) { group in
				let items = model.supported.filter { $0.group == group }
				if !items.isEmpty {
					Section(group) { ForEach(items) { ControlRow(control: $0) } }
				}
			}
		}
		.formStyle(.grouped)
		.disabled(!model.connected)
	}
}

struct ControlRow: View {
	@EnvironmentObject var model: BrioModel
	let control: Control

	var body: some View {
		let enabled = model.isEnabled(control)
		VStack(alignment: .leading, spacing: 2) {
			HStack {
				switch control.kind {
				case .toggle:
					Toggle(control.title, isOn: Binding(get: { model.value(control.id) != 0 }, set: { model.set(control.id, $0 ? 1 : 0) }))
				case .menu(let options):
					Picker(control.title, selection: Binding(get: { model.value(control.id) }, set: { model.set(control.id, $0) })) {
						ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
					}
				case .slider:
					let range = model.limits[control.id]!
					VStack(alignment: .leading, spacing: 0) {
						HStack {
							Text(control.title)
							Spacer()
							Text(display(model.value(control.id))).monospacedDigit().foregroundStyle(.secondary)
						}
						Slider(value: Binding(get: { Double(model.value(control.id)) }, set: { model.set(control.id, Int($0.rounded())) }),
							in: Double(range.min)...Double(range.max), step: Double(range.step))
						if !control.presets.isEmpty { presetButtons }
					}
				}
				Button { model.reset(control.id) } label: { Image(systemName: "arrow.counterclockwise") }
					.buttonStyle(.borderless).help("Default").disabled(!enabled)
			}
			if let hint = control.hint { Text(hint).font(.caption).foregroundStyle(.tertiary) }
		}
		.disabled(!enabled)
		.opacity(enabled ? 1 : 0.45)
	}

	private var presetButtons: some View {
		HStack(spacing: 6) {
			ForEach(control.presets, id: \.label) { preset in
				let active = preset.value != nil && model.value(control.id) == preset.value
				Button { if let v = preset.value { model.set(control.id, v) } } label: { Text(preset.label).frame(maxWidth: .infinity) }
					.buttonStyle(.bordered)
					.tint(active ? .accentColor : nil)
					.background(active ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
					.disabled(preset.value == nil)
					.help(preset.note ?? "")
			}
		}
		.padding(.top, 4)
	}

	private func display(_ raw: Int) -> String {
		let shown = Double(raw) / control.scale
		let text = control.scale == 1 ? String(raw) : String(format: "%.1f", shown)
		return text + (control.unitLabel.isEmpty ? "" : " " + control.unitLabel)
	}
}
