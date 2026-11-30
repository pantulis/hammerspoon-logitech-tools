import Foundation

enum Unit { case camera, processing }

enum Kind {
	case slider
	case toggle                       // 0 / 1
	case menu([(value: Int, label: String)])
}

/// One adjustable camera setting. Pan and tilt share a single 8-byte USB control, so they carry a `part`.
struct Control: Identifiable {
	let id: String
	let title: String
	let group: String
	let unit: Unit
	let selector: UInt8
	let length: Int
	var signed = false
	var kind: Kind = .slider
	var part: Int? = nil              // 0 = pan, 1 = tilt
	var unitLabel = ""
	var scale = 1.0                   // shown value = raw / scale
	var enabledWhen: (id: String, test: (Int) -> Bool)? = nil
	var hint: String? = nil
	var presets: [(label: String, value: Int?, note: String?)] = []   // quick buttons; a nil value is shown disabled, with its note
}

enum Catalog {
	static let all: [Control] = [
		Control(id: "ae_mode", title: "Exposure", group: "Exposure", unit: .camera, selector: 2, length: 1,
			kind: .menu([(8, "Automatic"), (1, "Manual")])),
		Control(id: "exposure_abs", title: "Exposure time", group: "Exposure", unit: .camera, selector: 4, length: 4,
			unitLabel: "ms", scale: 10, enabledWhen: ("ae_mode", { $0 == 1 }), hint: "Manual exposure only. Longer is brighter but blurrier."),
		Control(id: "gain", title: "Gain", group: "Exposure", unit: .processing, selector: 4, length: 2, hint: "Sensor amplification: brighter but noisier."),
		Control(id: "backlight_comp", title: "Backlight compensation", group: "Exposure", unit: .processing, selector: 1, length: 2, kind: .toggle),
		Control(id: "powerline", title: "Anti-flicker", group: "Exposure", unit: .processing, selector: 5, length: 1,
			kind: .menu([(1, "50 Hz"), (2, "60 Hz")]), hint: "Match your mains frequency (50 Hz in Europe)."),

		Control(id: "brightness", title: "Brightness", group: "Image", unit: .processing, selector: 2, length: 2),
		Control(id: "contrast", title: "Contrast", group: "Image", unit: .processing, selector: 3, length: 2),
		Control(id: "saturation", title: "Saturation", group: "Image", unit: .processing, selector: 7, length: 2),
		Control(id: "sharpness", title: "Sharpness", group: "Image", unit: .processing, selector: 8, length: 2),

		Control(id: "wb_auto", title: "Automatic white balance", group: "White balance", unit: .processing, selector: 11, length: 1, kind: .toggle),
		Control(id: "wb_temperature", title: "Temperature", group: "White balance", unit: .processing, selector: 10, length: 2,
			unitLabel: "K", enabledWhen: ("wb_auto", { $0 == 0 })),

		Control(id: "focus_auto", title: "Autofocus", group: "Focus", unit: .camera, selector: 8, length: 1, kind: .toggle),
		Control(id: "focus_abs", title: "Focus", group: "Focus", unit: .camera, selector: 6, length: 2,
			enabledWhen: ("focus_auto", { $0 == 0 }), hint: "0 is far, higher is closer."),
		Control(id: "zoom_abs", title: "Zoom", group: "Framing", unit: .camera, selector: 11, length: 2, unitLabel: "%", presets: [("×1", 100, nil), ("×1.5", 150, nil), ("×1.75", 175, nil), ("×2", 200, nil), ("×2.5", 250, nil), ("×3", 300, nil)]),
		Control(id: "pan", title: "Pan", group: "Framing", unit: .camera, selector: 13, length: 8, signed: true, part: 0,
			unitLabel: "°", scale: 3600, enabledWhen: ("zoom_abs", { $0 > 100 }), hint: "Works when zoomed in."),
		Control(id: "tilt", title: "Tilt", group: "Framing", unit: .camera, selector: 13, length: 8, signed: true, part: 1,
			unitLabel: "°", scale: 3600, enabledWhen: ("zoom_abs", { $0 > 100 }), hint: "Works when zoomed in."),
	]
	static let minZoom = 100
	static let groups = ["Framing", "Exposure", "Image", "White balance", "Focus"]
	/// Mode switches go first when applying a saved set, so the values that depend on them are accepted.
	static let applyFirst = ["ae_mode", "wb_auto", "focus_auto", "zoom_abs"]
}
