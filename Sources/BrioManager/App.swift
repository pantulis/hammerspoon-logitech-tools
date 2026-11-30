import SwiftUI

@main
struct BrioManagerApp: App {
	@StateObject private var model = BrioModel.shared
	@State private var showPreview = true
	@State private var askingName = false

	var body: some Scene {
		WindowGroup("Brio Manager") {
			ContentView(showPreview: $showPreview, askingName: $askingName)
				.environmentObject(model)
				.frame(minWidth: 640, minHeight: 560)
				.onAppear { model.start() }
		}
		.windowResizability(.contentMinSize)
		.defaultSize(width: 1040, height: 780)
		.commands {
			CommandMenu("Camera") {
				Button("Center on Face") { Task { await model.centerOnFace() } }
					.keyboardShortcut("f", modifiers: [.command, .shift])
					.disabled(!model.connected || model.isCentering || !showPreview)
				Divider()
				Menu("Presets") {
					ForEach(model.presets.keys.sorted(), id: \.self) { name in
						Button(name) { model.loadPreset(name) }
					}
					if !model.presets.isEmpty { Divider() }
					Button("Save Current Settings…") { askingName = true }
						.keyboardShortcut("s", modifiers: [.command, .shift])
					Menu("Delete") {
						ForEach(model.presets.keys.sorted(), id: \.self) { name in
							Button(name, role: .destructive) { model.deletePreset(name) }
						}
					}
					.disabled(model.presets.isEmpty)
				}
				.disabled(!model.connected)
				Button("Reset All to Defaults") { model.resetAll() }
					.keyboardShortcut("r", modifiers: [.command, .shift])
					.disabled(!model.connected)
			}
			CommandGroup(after: .toolbar) {
				Toggle("Show Live Picture", isOn: $showPreview)
					.keyboardShortcut("p", modifiers: [.command, .shift])
			}
		}

		Settings {
			SettingsView().environmentObject(model)
		}
	}
}

struct SettingsView: View {
	@EnvironmentObject var model: BrioModel

	var body: some View {
		Form {
			Toggle("Re-apply my settings when the camera connects", isOn: $model.rememberSettings)
			Text("The camera forgets its settings when it is unplugged or the Mac sleeps. With this on, Brio Manager puts back the last values you chose.")
				.font(.callout).foregroundStyle(.secondary)
		}
		.formStyle(.grouped)
		.frame(width: 440)
		.fixedSize(horizontal: false, vertical: true)
	}
}

struct ContentView: View {
	@EnvironmentObject var model: BrioModel
	@Binding var showPreview: Bool
	@Binding var askingName: Bool
	@State private var showInspector = true
	@State private var newPresetName = ""

	var body: some View {
		VStack(spacing: 0) {
			picture
			Divider()
			framing
		}
		.inspector(isPresented: $showInspector) {
			inspector.inspectorColumnWidth(min: 300, ideal: 340, max: 440)
		}
		.navigationTitle("Brio Manager")
		.navigationSubtitle(model.connected ? "Logitech BRIO" : "Not connected")
		.toolbar {
			ToolbarItemGroup {
				Menu {
					ForEach(model.presets.keys.sorted(), id: \.self) { name in
						Button(name) { model.loadPreset(name) }
					}
					if !model.presets.isEmpty { Divider() }
					Button("Save Current Settings…") { askingName = true }
				} label: { Label("Presets", systemImage: "slider.horizontal.below.rectangle") }
					.help("Load or save a set of camera settings")
					.disabled(!model.connected)
				Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
					.keyboardShortcut("i", modifiers: [.command, .option])
					.help(showInspector ? "Hide the settings" : "Show the settings")
			}
		}
		.onChange(of: askingName) { _, asking in if asking { newPresetName = "" } }
		.alert("Save Preset", isPresented: $askingName) {
			TextField("Name", text: $newPresetName)
			Button("Save") { model.savePreset(newPresetName) }
			Button("Cancel", role: .cancel) {}
		} message: {
			Text("Saves every camera setting under this name.")
		}
	}

	/// The live picture, or the standard empty state when there is nothing to show.
	@ViewBuilder private var picture: some View {
		if !model.connected {
			ContentUnavailableView("Connect your Brio", systemImage: "web.camera",
				description: Text("Plug in a Logitech BRIO and its settings appear here."))
		} else if showPreview {
			CameraPreview()
				.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
				.accessibilityLabel("Live camera picture")
		} else {
			ContentUnavailableView("Live picture is off", systemImage: "video.slash",
				description: Text("Choose View › Show Live Picture to see your changes as you make them."))
		}
	}

	/// Zoom, pan and tilt sit under the picture, so you can see the framing change while you adjust it.
	private var framing: some View {
		Form {
			Section {
				ForEach(model.supported.filter { $0.group == "Framing" }) { ControlRow(control: $0) }
			} header: {
				HStack(spacing: 8) {
					Text("Framing")
					Spacer()
					if model.isCentering { ProgressView().controlSize(.small) }
					if let message = model.centeringMessage { Text(message).font(.callout).foregroundStyle(.secondary).textCase(nil) }
					Button { Task { await model.centerOnFace() } } label: { Label("Center on My Face", systemImage: "face.dashed") }
						.textCase(nil)
						.disabled(model.isCentering || !showPreview)
						.help(showPreview ? "Pan and tilt so your face is in the middle of the picture" : "Turn the live picture on first")
				}
			}
		}
		.formStyle(.grouped)
		.frame(height: 330)
		.disabled(!model.connected)
	}

	private var inspector: some View {
		Form {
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
		VStack(alignment: .leading, spacing: 4) {
			HStack {
				switch control.kind {
				case .toggle:
					Toggle(control.title, isOn: Binding(get: { model.value(control.id) != 0 }, set: { model.set(control.id, $0 ? 1 : 0) }))
				case .menu(let options):
					Picker(control.title, selection: Binding(get: { model.value(control.id) }, set: { model.set(control.id, $0) })) {
						ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
					}
				case .slider:
					if let range = model.limits[control.id] {
						VStack(alignment: .leading, spacing: 4) {
							HStack {
								Text(control.title)
								Spacer()
								Text(display(model.value(control.id))).monospacedDigit().foregroundStyle(.secondary)
							}
							Slider(value: Binding(get: { Double(model.value(control.id)) }, set: { model.set(control.id, Int($0.rounded())) }),
								in: Double(range.min)...Double(range.max), step: Double(range.step))
								.labelsHidden()
								.accessibilityLabel(control.title)
								.accessibilityValue(display(model.value(control.id)))
							if !control.presets.isEmpty { presetPicker }
						}
					}
				}
				if changed {
					Button { model.reset(control.id) } label: { Image(systemName: "arrow.counterclockwise") }
						.buttonStyle(.borderless)
						.help("Reset \(control.title) to its default")
						.accessibilityLabel("Reset \(control.title)")
						.disabled(!enabled)
				}
			}
			if let hint = control.hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
		}
		.disabled(!enabled)
	}

	/// Whether the value differs from the camera's default: only then is there anything to reset.
	private var changed: Bool {
		guard let range = model.limits[control.id] else { return false }
		return model.value(control.id) != range.standard
	}

	/// Quick zoom steps as one segmented control. Nothing is selected while the slider sits between two of them.
	private var presetPicker: some View {
		Picker("\(control.title) presets", selection: Binding<Int?>(
			get: { let v = model.value(control.id); return control.presets.contains { $0.value == v } ? v : nil },
			set: { if let v = $0 { model.set(control.id, v) } }
		)) {
			ForEach(control.presets.filter { $0.value != nil }, id: \.label) { Text($0.label).tag($0.value) }
		}
		.pickerStyle(.segmented)
		.labelsHidden()
	}

	private func display(_ raw: Int) -> String {
		let shown = Double(raw) / control.scale
		let text = control.scale == 1 ? String(raw) : String(format: "%.1f", shown)
		return text + (control.unitLabel.isEmpty ? "" : " " + control.unitLabel)
	}
}
