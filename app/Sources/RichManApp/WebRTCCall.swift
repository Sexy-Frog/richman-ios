import Foundation
import AVFoundation
import WebRTC
import RichManCore

/// WebRTC audio call (Opus/DTLS-SRTP/ICE) with a TURN relay, matching how
/// Signal carries call media. Signaling (SDP) still travels over the existing
/// end-to-end encrypted relay messages; no trickle ICE is used, so the SDP
/// carries its own candidates and no extra message type is needed.
final class WebRTCCall: NSObject {
    private let factory: RTCPeerConnectionFactory
    private var connection: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var pendingCandidates: [RTCIceCandidate] = []
    private var remoteSet = false
    private var recoveryTask: DispatchWorkItem?

    var onConnected: (() -> Void)?
    var onFailed: (() -> Void)?

    /// Per-call ICE servers. TURN credentials come from the relay with a
    /// 10-minute lifetime; nothing long-lived ships in the binary.
    private let iceServers: [RTCIceServer]
    /// "Always relay calls": no host/srflx candidates, so the peer only sees
    /// the TURN server address.
    private let relayOnly: Bool

    private static let sslReady: Bool = { RTCInitializeSSL(); return true }()

    /// Build with relay-issued credentials, or STUN-only when issuance failed.
    static func configured(
        credentials: TurnCredentials?, relayOnly: Bool
    ) -> WebRTCCall {
        var servers: [RTCIceServer] = []
        if let credentials {
            servers.append(RTCIceServer(
                urlStrings: credentials.urls,
                username: credentials.username,
                credential: credentials.credential
            ))
        } else {
            servers.append(RTCIceServer(
                urlStrings: ["stun:kelvins.works:3478"]
            ))
        }
        return WebRTCCall(iceServers: servers, relayOnly: relayOnly)
    }

    init(iceServers: [RTCIceServer], relayOnly: Bool = false) {
        self.iceServers = iceServers
        self.relayOnly = relayOnly
        _ = Self.sslReady
        let encoder = RTCDefaultVideoEncoderFactory()
        let decoder = RTCDefaultVideoDecoderFactory()
        factory = RTCPeerConnectionFactory(
            encoderFactory: encoder, decoderFactory: decoder
        )
        super.init()
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = false
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.categoryOptions = [.allowBluetoothHFP]
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.sampleRate = 48_000
        config.ioBufferDuration = 0.01
        config.inputNumberOfChannels = 1
        config.outputNumberOfChannels = 1
        RTCAudioSessionConfiguration.setWebRTC(config)
    }

    /// CallKit activated the shared audio session.
    static func audioSessionActivated(_ session: AVAudioSession) {
        let rtc = RTCAudioSession.sharedInstance()
        rtc.audioSessionDidActivate(session)
        rtc.isAudioEnabled = true
    }

    static func audioSessionDeactivated(_ session: AVAudioSession) {
        let rtc = RTCAudioSession.sharedInstance()
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(session)
    }

    func prepare() {
        guard connection == nil else { return }
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherContinually
        config.iceTransportPolicy = relayOnly ? .relay : .all

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil, optionalConstraints: nil
        )
        let connection = factory.peerConnection(
            with: config, constraints: constraints, delegate: self
        )
        self.connection = connection

        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: [
                "googEchoCancellation": "true",
                "googAutoGainControl": "true",
                "googAutoGainControl2": "true",
                "googNoiseSuppression": "true",
                "googNoiseSuppression2": "true",
                "googHighpassFilter": "true",
                "googTypingNoiseDetection": "true",
                "googDAEchoCancellation": "true",
                "googAudioMirroring": "false",
            ],
            optionalConstraints: nil
        )
        let source = factory.audioSource(with: audioConstraints)
        let track = factory.audioTrack(with: source, trackId: "tenki-audio")
        audioTrack = track
        connection?.add(track, streamIds: ["tenki"])
    }

    /// Builds an offer with its candidates already gathered (vanilla ICE).
    func makeOffer(completion: @escaping (String?) -> Void) {
        prepare()
        guard let connection else { completion(nil); return }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "true"],
            optionalConstraints: nil
        )
        connection.offer(for: constraints) { sdp, _ in
            guard let sdp else { completion(nil); return }
            connection.setLocalDescription(sdp) { _ in
                self.waitForGathering(connection) {
                    completion(Self.tunedOpus(
                        connection.localDescription?.sdp
                    ))
                }
            }
        }
    }

    func makeAnswer(
        offerSdp: String, completion: @escaping (String?) -> Void
    ) {
        prepare()
        guard let connection else { completion(nil); return }
        let remote = RTCSessionDescription(type: .offer, sdp: offerSdp)
        connection.setRemoteDescription(remote) { error in
            guard error == nil else { completion(nil); return }
            self.remoteSet = true
            self.flushCandidates()
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: nil, optionalConstraints: nil
            )
            connection.answer(for: constraints) { sdp, _ in
                guard let sdp else { completion(nil); return }
                connection.setLocalDescription(sdp) { _ in
                    self.waitForGathering(connection) {
                        completion(Self.tunedOpus(
                            connection.localDescription?.sdp
                        ))
                    }
                }
            }
        }
    }

    func setAnswer(_ sdp: String, completion: @escaping (Bool) -> Void) {
        guard let connection else { completion(false); return }
        let remote = RTCSessionDescription(type: .answer, sdp: sdp)
        connection.setRemoteDescription(remote) { error in
            guard error == nil else { completion(false); return }
            self.remoteSet = true
            self.flushCandidates()
            completion(true)
        }
    }

    /// Signal carries Opus mono at ~32 kbps with in-band FEC and DTX off,
    /// 20 ms packets. WebRTC's defaults leave these implicit; pinning them in
    /// the fmtp line keeps both ends on the same, conversational profile.
    private static func tunedOpus(_ sdp: String?) -> String? {
        guard let sdp, !sdp.isEmpty else { return sdp }
        var lines = sdp.components(separatedBy: "\r\n")
        var opusPT: String?
        for line in lines where line.hasPrefix("a=rtpmap:") {
            let lower = line.lowercased()
            if lower.contains("opus/48000") {
                if let rest = line.split(separator: ":").dropFirst().first,
                   let pt = rest.split(separator: " ").first {
                    opusPT = String(pt)
                }
                break
            }
        }
        guard let pt = opusPT else { return sdp }
        let fmtp = "a=fmtp:\(pt) minptime=10;useinbandfec=1;usedtx=0;"
            + "maxaveragebitrate=32000;stereo=0;sprop-stereo=0"
        if let index = lines.firstIndex(where: { $0.hasPrefix("a=fmtp:\(pt) ") }) {
            lines[index] = fmtp
        } else if let index = lines.firstIndex(where: {
            $0.hasPrefix("a=rtpmap:\(pt) ")
        }) {
            lines.insert(fmtp, at: index + 1)
        }
        if !lines.contains(where: { $0.hasPrefix("a=ptime:") }),
           let index = lines.firstIndex(where: { $0.hasPrefix("m=audio ") }) {
            lines.insert("a=ptime:20", at: index + 1)
        }
        return lines.joined(separator: "\r\n")
    }

    func setMuted(_ muted: Bool) {
        audioTrack?.isEnabled = !muted
    }

    func setSpeaker(_ on: Bool) {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        try? session.overrideOutputAudioPort(on ? .speaker : .none)
        session.unlockForConfiguration()
    }

    func close() {
        recoveryTask?.cancel()
        recoveryTask = nil
        audioTrack?.isEnabled = false
        connection?.close()
        connection = nil
        audioTrack = nil
        RTCAudioSession.sharedInstance().isAudioEnabled = false
    }

    /// A Wi-Fi/cellular handoff can move the peer connection to `.disconnected`
    /// without failing it. Give it a short grace period to recover on its own;
    /// renegotiation/ICE restart needs a new offer, which this signaling path
    /// does not carry, so a prolonged disconnect falls back to the relay path.
    private func scheduleIceRecovery(_ connection: RTCPeerConnection) {
        recoveryTask?.cancel()
        let work = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            if connection.connectionState == .connected { return }
            self.onFailed?()
        }
        recoveryTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    // MARK: helpers

    private func waitForGathering(
        _ connection: RTCPeerConnection, completion: @escaping () -> Void
    ) {
        if connection.iceGatheringState == .complete {
            completion()
            return
        }
        // TURN candidates normally arrive within a second; cap the wait so a
        // blocked TURN port cannot stall the call setup.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            completion()
        }
    }

    private func flushCandidates() {
        guard remoteSet, let connection else { return }
        for candidate in pendingCandidates {
            connection.add(candidate)
        }
        pendingCandidates.removeAll()
    }
}

extension WebRTCCall: RTCPeerConnectionDelegate {
    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCIceConnectionState
    ) {
        switch newState {
        case .connected, .completed:
            recoveryTask?.cancel()
            recoveryTask = nil
            onConnected?()
        case .disconnected:
            scheduleIceRecovery(peerConnection)
        case .failed:
            recoveryTask?.cancel()
            recoveryTask = nil
            onFailed?()
        default:
            break
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCIceGatheringState
    ) {}

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCPeerConnectionState
    ) {
        if newState == .connected {
            recoveryTask?.cancel()
            recoveryTask = nil
            onConnected?()
        }
        if newState == .disconnected { scheduleIceRecovery(peerConnection) }
        if newState == .failed {
            recoveryTask?.cancel()
            recoveryTask = nil
            onFailed?()
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didGenerate candidate: RTCIceCandidate
    ) {
        if remoteSet {
            peerConnection.add(candidate)
        } else {
            pendingCandidates.append(candidate)
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didAdd stream: RTCMediaStream
    ) {}

    func peerConnection(
        _ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream
    ) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCSignalingState
    ) {}

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didRemove candidates: [RTCIceCandidate]
    ) {}

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didOpen dataChannel: RTCDataChannel
    ) {}
}
