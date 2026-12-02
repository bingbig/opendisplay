// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Receiver-side TCP listener, token handshake, deframing, and playback bridge
// for the system-audio side channel (PROTOCOL.md 6.8). All mutable state is
// confined to the queue passed to `start(...)`.

import Foundation
import Network

final class AudioReceiverChannel {
    /// Fired on `queue` whenever the bound listener port changes (nil when down).
    var onPortChanged: ((UInt16?) -> Void)?
    /// Fired on the main thread when active audio streaming starts or stops.
    var onActiveChanged: ((Bool) -> Void)?

    let player: AudioPlayer

    private var queue: DispatchQueue?
    private var listener: NWListener?
    private(set) var boundPort: UInt16?
    private var preferredPort: UInt16 = 9002
    private var triedFallbackPort = false

    private(set) var sessionToken: String?
    private var activeConnection: NWConnection?
    private var pendingConnections: [NWConnection] = []
    private var receiveBuffer = Data()
    private var isStreamingAudio = false

    init(player: AudioPlayer = AudioPlayer()) {
        self.player = player
    }

    /// Start listening on `preferredPort` (falling back to an OS-chosen free
    /// TCP port if `preferredPort` is already taken). Must be called on `queue`.
    func start(preferredPort: UInt16, on queue: DispatchQueue) {
        self.queue = queue
        self.preferredPort = preferredPort
        self.triedFallbackPort = false
        bindListener(port: NWEndpoint.Port(rawValue: preferredPort) ?? .any, on: queue)
    }

    /// Tear down the listener, active/pending sockets, and audio engine.
    /// Must be called on `queue`.
    func stop() {
        endSession()
        listener?.cancel()
        listener = nil
        if boundPort != nil {
            boundPort = nil
            onPortChanged?(nil)
        }
    }

    /// Rotate the session token and reset any previous sender's audio socket
    /// when a new video/control session is adopted. Must be called on `queue`.
    @discardableResult
    func beginSession() -> String {
        cancelConnections()
        player.resetBuffer()
        let fresh = AudioWire.makeToken()
        sessionToken = fresh
        return fresh
    }

    /// Retire the active session's audio socket and stop the audio engine so
    /// idle receivers consume zero audio resources. Must be called on `queue`.
    func endSession() {
        sessionToken = nil
        cancelConnections()
        player.stop()
    }

    private func cancelConnections() {
        activeConnection?.cancel()
        activeConnection = nil
        pendingConnections.forEach { $0.cancel() }
        pendingConnections.removeAll()
        receiveBuffer.removeAll(keepingCapacity: true)
        setStreamingAudio(false)
    }

    private func bindListener(port: NWEndpoint.Port, on queue: DispatchQueue) {
        listener?.cancel()
        listener = nil
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVoice

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params, on: port)
        } catch {
            if !triedFallbackPort, port != .any {
                triedFallbackPort = true
                Log.info("audio listener port \(port) busy (\(error)) — falling back to ephemeral port")
                bindListener(port: .any, on: queue)
            } else {
                Log.info("audio listener failed to create: \(error)")
            }
            return
        }

        listener = newListener
        newListener.newConnectionHandler = { [weak self, weak newListener] conn in
            guard let self, self.listener === newListener else {
                conn.cancel()
                return
            }
            self.acceptCandidate(conn, on: queue)
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener, self.listener === newListener else { return }
            switch state {
            case .ready:
                let actual = newListener.port?.rawValue
                if self.boundPort != actual {
                    self.boundPort = actual
                    if let actual {
                        Log.info("audio listener ready on tcp :\(actual)")
                    }
                    self.onPortChanged?(actual)
                }
            case .failed(let error):
                let wasBound = self.boundPort != nil
                self.boundPort = nil
                self.listener?.cancel()
                self.listener = nil
                if !wasBound, !self.triedFallbackPort, port != .any {
                    self.triedFallbackPort = true
                    Log.info("audio listener failed on :\(port) (\(error)) — retrying on ephemeral port")
                    self.bindListener(port: .any, on: queue)
                } else {
                    Log.info("audio listener failed: \(error)")
                    if wasBound { self.onPortChanged?(nil) }
                }
            case .cancelled:
                self.boundPort = nil
            default:
                break
            }
        }
        newListener.start(queue: queue)
    }

    private func acceptCandidate(_ conn: NWConnection, on queue: DispatchQueue) {
        guard sessionToken != nil else {
            conn.cancel()
            return
        }
        pendingConnections.append(conn)

        // Drop silent or unauthenticated connections within 3s so stray local
        // dials cannot pile up.
        let timeout = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn,
                  self.pendingConnections.contains(where: { $0 === conn }) else { return }
            self.pendingConnections.removeAll { $0 === conn }
            conn.cancel()
        }
        queue.asyncAfter(deadline: .now() + 3.0, execute: timeout)

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                self.readHandshakeLength(on: conn, timeout: timeout)
            case .failed, .cancelled:
                timeout.cancel()
                self.pendingConnections.removeAll { $0 === conn }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readHandshakeLength(on conn: NWConnection, timeout: DispatchWorkItem) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self,
                  self.pendingConnections.contains(where: { $0 === conn }) else { return }
            guard error == nil, let data, data.count == 4 else {
                timeout.cancel()
                self.pendingConnections.removeAll { $0 === conn }
                conn.cancel()
                return
            }
            let len = Int(UInt32(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
            guard len > 0, len <= 4_096 else {
                timeout.cancel()
                self.pendingConnections.removeAll { $0 === conn }
                conn.cancel()
                return
            }
            conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] payload, _, _, err in
                guard let self,
                      self.pendingConnections.contains(where: { $0 === conn }) else { return }
                timeout.cancel()
                self.pendingConnections.removeAll { $0 === conn }
                guard err == nil, let payload, payload.count == len,
                      let handshake = try? JSONDecoder().decode(AudioWire.Handshake.self, from: payload),
                      handshake.isValidFormat,
                      let expected = self.sessionToken,
                      handshake.token == expected else {
                    Log.info("audio channel rejected connection: invalid handshake or token mismatch")
                    conn.cancel()
                    return
                }
                self.adoptAudioConnection(conn)
            }
        }
    }

    private func adoptAudioConnection(_ conn: NWConnection) {
        activeConnection?.cancel()
        activeConnection = conn
        receiveBuffer.removeAll(keepingCapacity: true)
        player.resetBuffer()
        player.start()
        setStreamingAudio(true)

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.activeConnection === conn else { return }
            switch state {
            case .failed(let error):
                Log.info("audio channel failed: \(error)")
                self.activeConnection = nil
                self.player.stop()
                self.setStreamingAudio(false)
            case .cancelled:
                self.activeConnection = nil
                self.setStreamingAudio(false)
            default:
                break
            }
        }

        // Confirm end-to-end delivery so the sender knows the port isn't
        // silently swallowed and can safely mute local speakers if configured.
        let ack = Data("{\"type\":\"\(AudioWire.ackType)\"}".utf8)
        conn.send(content: AudioWire.encodeLengthPrefixed(ack),
                  completion: .contentProcessed { _ in })
        Log.info("audio channel active (48kHz stereo PCM)")
        receiveAudio(on: conn)
    }

    private func receiveAudio(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
            [weak self] data, _, isComplete, error in
            guard let self, self.activeConnection === conn else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                if !self.drainPackets() {
                    Log.info("audio channel framing error — closing audio socket")
                    conn.cancel()
                    self.activeConnection = nil
                    self.player.stop()
                    self.setStreamingAudio(false)
                    return
                }
            }
            if let error {
                Log.info("audio channel receive ended: \(error)")
                self.activeConnection = nil
                self.player.stop()
                self.setStreamingAudio(false)
                return
            }
            if isComplete {
                Log.info("audio channel closed by sender")
                self.activeConnection = nil
                self.player.stop()
                self.setStreamingAudio(false)
                return
            }
            self.receiveAudio(on: conn)
        }
    }

    /// Drain complete frames from `receiveBuffer`. Returns `false` if a frame
    /// header violates protocol bounds (corrupt stream).
    private func drainPackets() -> Bool {
        var cursor = receiveBuffer.startIndex
        let maxPayload = AudioWire.packetHeaderBytes + AudioWire.maxAcceptedFramesPerPacket * AudioWire.bytesPerFrame
        while receiveBuffer.distance(from: cursor, to: receiveBuffer.endIndex) >= 4 {
            let len = receiveBuffer[cursor..<receiveBuffer.index(cursor, offsetBy: 4)]
                .withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard len > 0, len <= maxPayload else { return false }
            guard receiveBuffer.distance(from: cursor, to: receiveBuffer.endIndex) >= 4 + len else { break }
            let start = receiveBuffer.index(cursor, offsetBy: 4)
            let end = receiveBuffer.index(start, offsetBy: len)
            let frameData = Data(receiveBuffer[start..<end])
            if let unpacked = AudioWire.decodeAudioPacket(frameData) {
                player.enqueueS16LE(frameData,
                                    pcmOffset: unpacked.pcmOffset,
                                    pcmByteCount: unpacked.pcmByteCount,
                                    frameCount: unpacked.header.frameCount)
            }
            cursor = end
        }
        if cursor > receiveBuffer.startIndex {
            receiveBuffer.removeSubrange(receiveBuffer.startIndex..<cursor)
        }
        return true
    }

    private func setStreamingAudio(_ active: Bool) {
        guard isStreamingAudio != active else { return }
        isStreamingAudio = active
        DispatchQueue.main.async { [weak self] in
            self?.onActiveChanged?(active)
        }
    }
}
