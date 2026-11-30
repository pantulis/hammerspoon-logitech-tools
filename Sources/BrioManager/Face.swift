import AVFoundation
import Vision

/// The Brio's live video, shared by the preview and the face finder. Only runs while the preview is on screen.
final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
	static let shared = CameraFeed()
	let session = AVCaptureSession()
	private let output = AVCaptureVideoDataOutput()
	private let queue = DispatchQueue(label: "briomanager.feed")
	private let lock = NSLock()
	private var latestBuffer: CVPixelBuffer?
	private var configured = false

	/// Adds the Brio as the session's input; false if it isn't found (or camera access was refused).
	func configure() -> Bool {
		if configured { return true }
		let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera], mediaType: .video, position: .unspecified)
		guard let camera = discovery.devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("brio") }),
			let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return false }
		session.addInput(input)
		output.alwaysDiscardsLateVideoFrames = true
		output.setSampleBufferDelegate(self, queue: queue)
		if session.canAddOutput(output) { session.addOutput(output) }
		configured = true
		return true
	}

	func start() {
		guard configure(), !session.isRunning else { return }
		DispatchQueue.global().async { self.session.startRunning() }
	}

	func stop() {
		guard session.isRunning else { return }
		DispatchQueue.global().async { self.session.stopRunning() }
	}

	func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
		guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
		lock.lock(); latestBuffer = buffer; lock.unlock()
	}

	func latest() -> CVPixelBuffer? {
		lock.lock(); defer { lock.unlock() }
		return latestBuffer
	}
}

enum FaceFinder {
	/// The point to centre, averaged over a few frames, in Vision's normalised coordinates (0...1, origin bottom-left); nil if no face is seen.
	/// Horizontally it is the middle of the face; vertically it is the eyes, because the face box runs forehead to chin and its middle
	/// sits below the eyes, which made the picture look too low.
	static func faceCenter(frames: Int = 3) async -> CGPoint? { await measure(frames: frames).map { CGPoint(x: $0.x, y: $0.eyesY) } }

	/// Face middle (x), eye line and the face box's own middle (the last for comparison), averaged over a few frames.
	static func measure(frames: Int = 3) async -> (x: Double, eyesY: Double, boxMidY: Double, usedLandmarks: Bool)? {
		var points: [(Double, Double, Double, Bool)] = []
		for _ in 0..<frames {
			try? await Task.sleep(nanoseconds: 100_000_000)
			guard let buffer = CameraFeed.shared.latest() else { continue }
			let request = VNDetectFaceLandmarksRequest()
			guard (try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])) != nil,
				let face = request.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { continue }
			let box = face.boundingBox
			var eyesY = box.minY + box.height * 0.62   // typical eye line, if the landmarks are missing
			var landmarks = false
			if let left = face.landmarks?.leftEye?.normalizedPoints, let right = face.landmarks?.rightEye?.normalizedPoints, !left.isEmpty, !right.isEmpty {
				let all = left + right
				eyesY = box.minY + box.height * (all.map { Double($0.y) }.reduce(0, +) / Double(all.count))
				landmarks = true
			}
			points.append((box.midX, eyesY, box.midY, landmarks))
		}
		guard !points.isEmpty else { return nil }
		let n = Double(points.count)
		return (points.map { $0.0 }.reduce(0, +) / n, points.map { $0.1 }.reduce(0, +) / n, points.map { $0.2 }.reduce(0, +) / n, points.allSatisfy { $0.3 })
	}
}
