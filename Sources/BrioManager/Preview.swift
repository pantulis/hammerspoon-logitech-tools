import AVFoundation
import SwiftUI

/// Live picture from the Brio, so changes can be judged by eye. Purely a viewer: all settings go over USB (UVC.swift).
struct CameraPreview: NSViewRepresentable {
	final class Holder: NSView {
		private var previewLayer: AVCaptureVideoPreviewLayer?

		func start() {
			switch AVCaptureDevice.authorizationStatus(for: .video) {
			case .authorized: attach()
			case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { if ok { self.attach() } } }
			default: break
			}
		}

		private func attach() {
			guard previewLayer == nil, CameraFeed.shared.configure() else { return }
			let preview = AVCaptureVideoPreviewLayer(session: CameraFeed.shared.session)
			preview.videoGravity = .resizeAspect
			wantsLayer = true
			layer = CALayer()
			layer?.backgroundColor = NSColor.black.cgColor
			preview.frame = bounds
			preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
			layer?.addSublayer(preview)
			previewLayer = preview
			CameraFeed.shared.start()
		}
	}

	func makeNSView(context: Context) -> Holder {
		let view = Holder()
		view.start()
		return view
	}

	func updateNSView(_ view: Holder, context: Context) {}

	static func dismantleNSView(_ view: Holder, coordinator: ()) { CameraFeed.shared.stop() }
}
