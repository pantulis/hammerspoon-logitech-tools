import AppKit
import Network

/// Loopback websocket server the controlling script (Hammerspoon) connects to. It listens on 127.0.0.1 only and
/// trusts a connection once it sends a `hello` carrying the shared token; everything before that is ignored.
final class Link {
	var onConnect: (() -> Void)?
	var onMessage: (([String: Any]) -> Void)?
	var onDisconnect: (() -> Void)?
	var onReady: (() -> Void)?   // the port is bound: we are the one and only helper

	private let port: UInt16
	private var listener: NWListener?
	private var trusted: NWConnection?
	var isConnected: Bool { trusted != nil }

	init(port: UInt16) { self.port = port }

	func start() {
		_ = Self.token()   // create the token file up front so the script can read it before its first connect
		let websocket = NWProtocolWebSocket.Options()
		websocket.autoReplyPing = true
		websocket.maximumMessageSize = 64 * 1024
		let parameters = NWParameters.tcp
		parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
		parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
		parameters.allowLocalEndpointReuse = true
		do {
			let listener = try NWListener(using: parameters)
			listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
			listener.stateUpdateHandler = { [weak self] state in
				guard let self else { return }
				switch state {
				case .ready: self.onReady?()
				case .failed(let error): log("listener failed: \(error)"); exit(1)
				default: break
				}
			}
			listener.start(queue: .main)
			self.listener = listener
		} catch {
			log("listener could not start: \(error)")
			exit(1)
		}
	}

	func send(_ object: [String: Any]) {
		guard let connection = trusted, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
		let context = NWConnection.ContentContext(identifier: "frame", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
		connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
	}

	private func accept(_ connection: NWConnection) {
		connection.stateUpdateHandler = { [weak self, weak connection] state in
			guard let self, let connection else { return }
			if case .failed = state { self.dropped(connection) }
			if case .cancelled = state { self.dropped(connection) }
		}
		connection.start(queue: .main)
		receive(connection)
		DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak connection] in
			guard let self, let connection, connection !== self.trusted else { return }
			connection.cancel()   // a peer that never says hello isn't our script
		}
	}

	private func receive(_ connection: NWConnection) {
		connection.receiveMessage { [weak self] data, context, _, error in
			guard let self else { return }
			let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
			if metadata?.opcode == .close {
				connection.cancel()
				return
			}
			if let data, metadata?.opcode == .text { self.handle(data, from: connection) }
			if error == nil { self.receive(connection) } else { connection.cancel() }
		}
	}

	private func handle(_ data: Data, from connection: NWConnection) {
		guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let type = object["type"] as? String else { return }
		if type == "hello" {
			guard let token = object["token"] as? String, !token.isEmpty, token == Self.token() else {
				log("rejected a connection with a bad token")
				connection.cancel()
				return
			}
			if let previous = trusted, previous !== connection {
				trusted = nil
				previous.cancel()
			}
			trusted = connection
			onConnect?()
		} else if connection === trusted {
			onMessage?(object)
		}
	}

	private func dropped(_ connection: NWConnection) {
		if connection === trusted { trusted = nil; onDisconnect?() }
	}

	/// Random token shared through a private file (same one n4ed uses), so other local processes can't drive the mouse.
	static func token() -> String {
		let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Auriteq")
		let file = directory.appendingPathComponent("bridge-token")
		if let existing = try? String(contentsOf: file, encoding: .utf8), !existing.isEmpty {
			return existing.trimmingCharacters(in: .whitespacesAndNewlines)
		}
		var bytes = [UInt8](repeating: 0, count: 32)
		guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
		let token = bytes.map { String(format: "%02x", $0) }.joined()
		do {
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			try token.write(to: file, atomically: true, encoding: .utf8)
			try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
		} catch {
			log("token file failed: \(error)")
		}
		return token
	}
}
