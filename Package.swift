// swift-tools-version:5.9
import PackageDescription

let hid: [LinkerSetting] = [.linkedFramework("AppKit"), .linkedFramework("IOKit")]

let package = Package(
	name: "LogitechTools",
	platforms: [.macOS("14.0")],
	targets: [
		.executableTarget(name: "mxd", path: "Sources/mxd", linkerSettings: hid),
		.executableTarget(name: "mxkd", path: "Sources/mxkd", linkerSettings: hid),
		.executableTarget(name: "BrioManager", path: "Sources/BrioManager"),
	]
)
