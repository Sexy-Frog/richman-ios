import SwiftUI
import UIKit
import AVFoundation
import Network
import RichManCore

/// App-to-app voice call. Signaling and ADPCM audio travel through the same
/// libsignal-encrypted relay envelopes as messages (no server or third party
/// sees or routes the call). Tor adds noticeable latency.
@MainActor
final class CallStore: ObservableObject {
    enum Phase: Equatable {
        case idle, calling, incoming, active, ended
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var peerName = ""
    @Published private(set) var seconds = 0
    @Published private(set) var muted = false
    @Published private(set) var speaker = false
    /// Shown while audio stops arriving (network handoff, Tor hiccup).
    @Published private(set) var connectionNote: String?
    @Published private(set) var error: String?
    /// True while the system CallKit UI owns the call (app was backgrounded
    /// when the offer arrived). The in-app overlay stays hidden in that case.
    @Published private(set) var usesSystemUI = false
    private(set) var peerId = ""
    private var callId = ""
    private var timer: Timer?
    private var timeoutTask: Task<Void, Never>?
    private var audio: CallAudioEngine?
    private var seq: Int64 = 0
    private var negotiatedRate = 48_000
    private var negotiatedCodec: CallCodec = .adpcm
    private var rtcCall: WebRTCCall?
    private var usingRTC = false
    private var rtcFallback: Task<Void, Never>?
    private var pendingAnswerSdp: String?
    /// Cap on audio packets waiting for Tor. Dropping frames keeps latency
    /// bounded instead of letting the call fall seconds behind.
    private var audioInFlight = 0
    private var lastAudioAt: Date?
    private var watchdog: Timer?
    private let pathMonitor = NWPathMonitor()
    private var pathSatisfied = true
    private var monitoring = false
    private var routeObserver: NSObjectProtocol?
    /// Reorder buffer: relay/Tor can deliver audio packets out of order, and
    /// retries can duplicate them. Play in sequence and skip a lost packet
    /// after a short wait.
    private var audioExpected: Int64?
    private var audioBuffered: [Int64: (data: Data, batched: Bool)] = [:]
    private var audioGapTask: Task<Void, Never>?

    /// Wired by RootView.
    var sendPayload: ((String, Data, Bool, Bool, (() -> Void)?) -> Void)?
    /// Re-attaches the relay when a lock-screen answer needs to send signaling
    /// while the app is in the background.
    var onEnsureRelay: (() -> Void)?
    private var lastAnswer: CallSignal?
    private var offerRetry: Task<Void, Never>?
    var onFastPolling: ((Bool, String?) -> Void)?
    var nameResolver: ((String) -> String?)?
    /// The caller's own display name, embedded in the offer so a cold-start
    /// CallKit screen never falls back to "着信".
    var myDisplayName: (() -> String?)?
    /// Wired by AppServices: short-lived TURN credentials from the relay.
    var turnCredentials: (() async -> TurnCredentials?)?
    /// (peerId, active seconds, outgoing, missed) after a call ends.
    var onCallEnded: ((String, Int, Bool, Bool) -> Void)?
    /// Called after the call is fully torn down (reports the end to CallKit).
    var onCallFinished: (() -> Void)?
    private var isOutgoing = false
    private var wasActive = false
    private var acceptWhenOffered = false

    init() {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "rm.call") {
        case "incoming":
            peerName = "アリス"
            phase = .incoming
        case "active":
            peerName = "アリス"
            phase = .active
            startTimer()
        default:
            break
        }
        #endif
    }

    // MARK: outgoing

    #if DEBUG
    func debugActivate() {
        guard phase == .idle else { return }
        peerName = "アリス"
        phase = .active
        startTimer()
    }
    #endif

    func startCall(peerId: String, name: String) {
        guard phase == .idle || phase == .ended else { return }
        ensureMic { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.error = "マイクの権限がありません"
                return
            }
            self.callId = UUID().uuidString
            self.peerId = peerId
            self.peerName = name
            self.error = nil
            self.phase = .calling
            self.isOutgoing = true
            self.wasActive = false
            self.acceptWhenOffered = false
            self.usesSystemUI = false
            self.negotiatedRate = 48_000
            self.negotiatedCodec = .opus
            self.beginRTCOrRelayOffer()
            self.onFastPolling?(true, self.peerId)
            CallRinger.shared.startOutgoing()
            self.armTimeout("応答がありません")
        }
    }

    func accept() {
        accept(fromSystem: false)
    }

    /// Shared by the in-app button and CallKit's answer action. A system answer
    /// keeps CallKit as the call owner (the audio session and background
    /// execution stay valid); an in-app answer dismisses the ringing CallKit UI
    /// because the app is already in the foreground.
    private func accept(fromSystem: Bool) {
        guard phase == .incoming else { return }
        if !fromSystem {
            // If CallKit was ringing (system UI), the in-app answer takes over.
            CallKitManager.shared.answerFromApp()
        }
        var answer = CallSignal(
            t: MessageType.callAnswer.rawValue, id: callId,
            sr: negotiatedRate,
            codec: negotiatedCodec == .opus ? CallCodec.opus.rawValue : nil
        )
        if let rtc = rtcCall {
            if let sdp = pendingAnswerSdp, !sdp.isEmpty {
                answer.rtc = 1
                answer.sdp = sdp
                pendingAnswerSdp = nil
            } else {
                rtc.close()
                rtcCall = nil
            }
        }
        lastAnswer = answer
        // The answer can be lost while the app is still coming to the
        // foreground (transport not attached, Tor not ready). Resend twice;
        // the caller ignores duplicates once it is active.
        sendWithRetries(answer, delays: [1_500_000_000, 3_500_000_000])
        activate()
    }

    private func sendWithRetries(_ signal: CallSignal, delays: [UInt64]) {
        send(signal)
        for delay in delays {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard let self, self.phase != .idle else { return }
                self.send(signal)
            }
        }
    }

    /// Caller side: keep offering while ringing so a lost answer or a missed
    /// wake-up does not strand the call.
    private func scheduleOfferRetries(_ offer: CallSignal) {
        offerRetry?.cancel()
        offerRetry = Task { @MainActor [weak self] in
            for delay in [6_000_000_000, 12_000_000_000] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled,
                      self.phase == .calling, self.callId == offer.id else {
                    return
                }
                self.send(offer)
            }
        }
    }

    func decline() {
        if !callId.isEmpty {
            send(CallSignal(t: MessageType.callEnd.rawValue,
                            id: callId, why: "decline"))
        }
        finish()
    }

    func end() {
        if !callId.isEmpty {
            sendWithRetries(
                CallSignal(t: MessageType.callEnd.rawValue, id: callId),
                delays: [1_500_000_000, 3_500_000_000]
            )
        }
        finish()
    }

    /// CallKit answer. If the encrypted offer has not arrived yet (network is
    /// still fetching), connect as soon as it does. CallKit stays the call
    /// owner here: that keeps the audio session and background execution
    /// valid while the app is being brought to the foreground.
    func acceptFromSystem() {
        if phase == .incoming {
            accept(fromSystem: true)
        } else if phase == .idle || phase == .ended {
            acceptWhenOffered = true
        }
    }

    /// CallKit decline/end. Works even if the offer has not been fetched.
    func endFromSystem() {
        if phase == .incoming {
            decline()
        } else if phase == .calling || phase == .active {
            end()
        } else {
            finish()
        }
        CallKitManager.shared.reportEndedIfNeeded()
    }

    func setMutedFromSystem(_ value: Bool) {
        guard phase == .active else { return }
        muted = value
        if usingRTC { rtcCall?.setMuted(value) } else { audio?.setMuted(value) }
    }

    func setUsesSystemUI(_ value: Bool) {
        usesSystemUI = value
    }

    func toggleMute() {
        guard phase == .active else { return }
        muted.toggle()
        if usingRTC { rtcCall?.setMuted(muted) } else { audio?.setMuted(muted) }
    }

    func toggleSpeaker() {
        guard phase == .active else { return }
        speaker.toggle()
        if usingRTC { rtcCall?.setSpeaker(speaker) } else { audio?.setSpeaker(speaker) }
    }

    /// Re-apply the chosen output after CallKit reconfigures the session.
    func refreshAudioRoute() {
        guard phase == .active else { return }
        if usingRTC { rtcCall?.setSpeaker(speaker); return }
        audio?.setSpeaker(speaker)
    }

    // MARK: inbound

    func handleSignal(from peerId: String, signal: CallSignal) {
        switch signal.t {
        case MessageType.callOffer.rawValue:
            guard phase == .idle || phase == .ended else {
                if signal.id == callId {
                    // A repeated offer for the same call (caller retry): if we
                    // already answered, repeat the answer instead of busy.
                    if phase == .active, let answer = lastAnswer {
                        send(answer)
                    }
                    return
                }
                send(CallSignal(t: MessageType.callEnd.rawValue,
                                id: signal.id, why: "busy"), to: peerId)
                return
            }
            callId = signal.id
            self.peerId = peerId
            isOutgoing = false
            wasActive = false
            let fallback = signal.n?.isEmpty == false ? signal.n! : "着信"
            peerName = nameResolver?(peerId) ?? fallback
            if signal.codec == CallCodec.opus.rawValue {
                negotiatedCodec = .opus
                negotiatedRate = min(48_000, signal.sr ?? 48_000)
            } else {
                negotiatedCodec = .adpcm
                negotiatedRate = min(16_000, signal.sr ?? 8_000)
            }
            if signal.rtc == 1, rtcAllowed, let sdp = signal.sdp,
               !sdp.isEmpty {
                let id = callId
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let credentials = await self.turnCredentials?()
                    // phase is still .idle here; it becomes .incoming below.
                    guard self.callId == id, self.phase == .idle else {
                        return
                    }
                    let relayOnly = UserDefaults.standard.bool(
                        forKey: "rm.relayCalls"
                    )
                    let rtc = WebRTCCall.configured(
                        credentials: credentials, relayOnly: relayOnly
                    )
                    rtc.onConnected = { [weak self] in
                        Task { @MainActor in self?.rtcConnected() }
                    }
                    rtc.onFailed = { [weak self] in
                        Task { @MainActor in self?.rtcFailed() }
                    }
                    self.rtcCall = rtc
                    rtc.makeAnswer(offerSdp: sdp) { [weak self] answer in
                        Task { @MainActor in self?.pendingAnswerSdp = answer }
                    }
                }
            } else {
                rtcCall?.close()
                rtcCall = nil
            }
            error = nil
            phase = .incoming
            // The VoIP push already put the native call screen on the lock
            // screen; update its caller name once the offer is decrypted.
            CallKitManager.shared.updateCaller(name: peerName)
            CallRinger.shared.startIncoming()
            armTimeout("応答がありません")
            if acceptWhenOffered {
                acceptWhenOffered = false
                accept(fromSystem: true)
            }

        case MessageType.callAnswer.rawValue:
            guard phase == .calling, signal.id == callId else { return }
            if signal.codec == CallCodec.opus.rawValue {
                negotiatedCodec = .opus
                negotiatedRate = min(48_000, signal.sr ?? 48_000)
            } else {
                negotiatedCodec = .adpcm
                negotiatedRate = min(16_000, signal.sr ?? 8_000)
            }
            if signal.rtc == 1, let rtc = rtcCall,
               let sdp = signal.sdp, !sdp.isEmpty {
                rtc.setAnswer(sdp) { ok in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if ok {
                            self.usingRTC = true
                        } else {
                            self.fallbackToRelay()
                        }
                    }
                }
            } else if signal.rtc != 1 {
                // The peer answered without WebRTC: use the relay path at once.
                rtcCall?.close()
                rtcCall = nil
            }
            activate()

        case MessageType.callEnd.rawValue:
            // An empty id is the callee's "reject without having fetched the
            // offer" signal (CallKit decline/end while the app was closed).
            if signal.id.isEmpty {
                guard peerId == self.peerId,
                      phase == .calling || phase == .incoming || phase == .active
                else { return }
                if signal.why == "decline" {
                    finish(error: "通話が拒否されました")
                } else {
                    finish()
                }
                return
            }
            guard signal.id == callId, peerId == self.peerId else { return }
            if signal.why == "busy" {
                finish(error: "通話中です")
            } else if signal.why == "decline" {
                finish(error: "通話が拒否されました")
            } else if signal.why == "mic" || signal.why == "audio" {
                finish(error: "相手が通話を開始できませんでした")
            } else {
                finish()
            }

        default:
            break
        }
    }

    func handleAudio(from peerId: String, packet: CallAudio) {
        guard phase == .active, packet.id == callId, peerId == self.peerId else {
            return
        }
        guard let data = try? Base64URL.decode(packet.d) else { return }
        lastAudioAt = Date()
        if connectionNote != nil { connectionNote = nil }
        let seq = packet.seq
        guard let expected = audioExpected else {
            audioExpected = seq + 1
            playAudio(data, batched: packet.m == 1)
            return
        }
        if seq < expected {                     // duplicate or too late
            audio?.noteNetworkStress()
            return
        }
        if seq == expected {
            audio?.noteStablePacket()
            playAudio(data, batched: packet.m == 1)
            audioExpected = expected + 1
            drainAudioBuffer()
            return
        }
        // A gap: grow the jitter target and wait only briefly for the missing
        // packet before concealing and moving on.
        audio?.noteNetworkStress()
        guard audioBuffered.count < 8 else { return }
        audioBuffered[seq] = (data, packet.m == 1)
        scheduleGapFlush()
    }

    private func playAudio(_ data: Data, batched: Bool) {
        guard batched else {
            audio?.enqueue(data)
            return
        }
        if let frames = CallAudioEngine.unpack(data), !frames.isEmpty {
            for frame in frames { audio?.enqueue(frame) }
        } else {
            audio?.enqueue(data)
        }
    }

    private func drainAudioBuffer() {
        guard var expected = audioExpected else { return }
        while let item = audioBuffered.removeValue(forKey: expected) {
            playAudio(item.data, batched: item.batched)
            expected += 1
        }
        audioExpected = expected
        audioGapTask?.cancel()
        audioGapTask = nil
        if !audioBuffered.isEmpty { scheduleGapFlush() }
    }

    /// A lost packet must not stall the stream. 120 ms is enough for ordinary
    /// reordering on LTE/Wi-Fi; waiting 400 ms (the old value) was audible as a
    /// hole in the conversation.
    private func scheduleGapFlush() {
        audioGapTask?.cancel()
        audioGapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            guard let expected = self.audioExpected,
                  let next = self.audioBuffered.keys.min() else { return }
            let missing = max(1, min(Int(next - expected), 4))
            let perPacket = self.audio?.framesPerPacket ?? 1
            let total = missing * perPacket
            let nextData = self.audioBuffered[next]?.data
            // FEC in the next packet covers only the frame immediately before
            // it. Conceal the earlier gaps first, then let FEC fill the last
            // one, preserving playback order.
            let fec = self.negotiatedCodec == .opus && nextData != nil
            let earlier = max(0, total - (fec ? 1 : 0))
            if earlier > 0 { self.audio?.conceal(count: earlier) }
            if let nextData, fec {
                if self.audio?.recover(nextData) != true {
                    self.audio?.conceal(count: 1)
                }
            }
            self.audioExpected = next
            self.drainAudioBuffer()
        }
    }

    // MARK: audio lifecycle

    private func activate() {
        CallRinger.shared.stop()
        timeoutTask?.cancel()
        timeoutTask = nil
        phase = .active
        seconds = 0
        seq = 0
        audioInFlight = 0
        audioExpected = nil
        audioBuffered.removeAll()
        audioGapTask?.cancel()
        audioGapTask = nil
        wasActive = true
        startTimer()
        startConnectionWatch()
        onFastPolling?(true, peerId)
        ensureMic { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.send(CallSignal(t: MessageType.callEnd.rawValue,
                                     id: self.callId, why: "mic"))
                self.finish(error: "マイクの権限がありません")
                return
            }
            if self.rtcCall != nil {
                self.scheduleRTCFallback()
            } else {
                self.startAudio(attempt: 0)
            }
        }
    }

    /// WebRTC media is temporarily disabled. The one-sided fallback could
    /// leave the caller on RTC and the callee on relay audio (or the reverse),
    /// which is silence. Calls use the relay audio path until both sides can
    /// switch together.
    private var rtcAllowed: Bool { false }

    private func beginRTCOrRelayOffer() {
        guard rtcAllowed else {
            sendRelayOffer()
            return
        }
        let id = callId
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Short-lived TURN credentials are fetched before the offer so the
            // callee can answer with a matching relay allocation.
            let credentials = await self.turnCredentials?()
            guard self.callId == id, self.phase == .calling else { return }
            let relayOnly = UserDefaults.standard.bool(
                forKey: "rm.relayCalls"
            )
            if relayOnly && credentials == nil {
                // Relay-only was requested but no TURN is available: keep the
                // IP private and use the relay audio path instead of leaking
                // host candidates.
                self.sendRelayOffer()
                return
            }
            let rtc = WebRTCCall.configured(
                credentials: credentials, relayOnly: relayOnly
            )
            rtc.onConnected = { [weak self] in
                Task { @MainActor in self?.rtcConnected() }
            }
            rtc.onFailed = { [weak self] in
                Task { @MainActor in self?.rtcFailed() }
            }
            self.rtcCall = rtc
            rtc.makeOffer { [weak self] sdp in
                Task { @MainActor in
                    guard let self, self.callId == id,
                          self.phase == .calling else { return }
                    let usable = sdp?.contains("candidate:") == true
                    let offer = CallSignal(
                        t: MessageType.callOffer.rawValue, id: id,
                        n: self.myDisplayName?(), sr: 48_000,
                        codec: CallCodec.opus.rawValue,
                        rtc: usable ? 1 : nil, sdp: usable ? sdp : nil
                    )
                    self.send(offer)
                    self.scheduleOfferRetries(offer)
                }
            }
        }
    }

    private func sendRelayOffer() {
        let offer = CallSignal(
            t: MessageType.callOffer.rawValue, id: callId,
            n: myDisplayName?(), sr: 48_000, codec: CallCodec.opus.rawValue
        )
        send(offer)
        scheduleOfferRetries(offer)
    }

    private func scheduleRTCFallback() {
        rtcFallback?.cancel()
        rtcFallback = Task { @MainActor [weak self] in
            // Give ICE/TURN a little more time than before; falling back to
            // the relay path while WebRTC was about to connect made calls
            // sound worse for no reason.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled, !self.usingRTC else { return }
            self.fallbackToRelay()
        }
    }

    private func rtcConnected() {
        guard phase == .active else { return }
        usingRTC = true
        rtcFallback?.cancel()
        rtcFallback = nil
        connectionNote = nil
        // Keep the CallKit/WebRTC audio session active; only tear down the
        // relay player/engine.
        audio?.stop(deactivateSession: false)
        audio = nil
    }

    private func rtcFailed() {
        guard phase == .active else { return }
        // Fall back for this call only. A single ICE failure (one network,
        // one Lockdown Mode moment) must not downgrade every later call to
        // relay audio for the rest of the app session.
        fallbackToRelay()
    }

    private func fallbackToRelay() {
        rtcFallback?.cancel()
        rtcFallback = nil
        rtcCall?.close()
        rtcCall = nil
        usingRTC = false
        startAudio(attempt: 0)
    }

    /// Start capture/playback. When the call was answered from the system UI
    /// CallKit may still be deactivating its audio session for a moment, so a
    /// failed activation is retried instead of ending the call immediately.
    private func startAudio(attempt: Int) {
        guard phase == .active else { return }
        do {
            let engine = CallAudioEngine(
                rate: negotiatedRate, codec: negotiatedCodec
            )
            // The tap fires on the realtime audio thread; hop back to the main
            // actor before touching @Published state or the relay.
            engine.onChunk = { [weak self] chunk in
                Task { @MainActor in self?.sendAudio(chunk) }
            }
            engine.onSpeakerChange = { [weak self] on in
                Task { @MainActor in self?.speaker = on }
            }
            engine.onInterruption = { [weak self] began in
                Task { @MainActor in
                    guard let self else { return }
                    if began {
                        self.error = "通話が一時停止しています"
                    } else {
                        self.error = nil
                    }
                }
            }
            try engine.start(speaker: speaker)
            audio = engine
        } catch {
            guard attempt < 5 else {
                send(CallSignal(t: MessageType.callEnd.rawValue,
                                id: callId, why: "audio"))
                finish(error: "通話を開始できませんでした")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                [weak self] in
                self?.startAudio(attempt: attempt + 1)
            }
        }
    }

    private func sendAudio(_ data: Data) {
        guard phase == .active, !usingRTC, !callId.isEmpty else { return }
        // With 20 ms packets, eight in flight is ~160 ms of queue. That is
        // enough headroom for a slow LTE/relay RTT without dropping frames;
        // beyond it, a fresh frame would only arrive too late anyway.
        guard audioInFlight < 8, let send = sendPayload else { return }
        let packet = CallAudio(
            id: callId, peer: peerId, seq: seq, d: Base64URL.encode(data),
            m: audio?.isBatched == true ? 1 : nil
        )
        seq += 1
        guard let json = try? packet.toPayloadJSON() else { return }
        audioInFlight += 1
        sendPayload?(peerId, json, true, false) { [weak self] in
            self?.audioInFlight = max(0, (self?.audioInFlight ?? 1) - 1)
        }
    }

    private func send(_ signal: CallSignal, to peerId: String? = nil) {
        onEnsureRelay?()
        guard let json = try? signal.toPayloadJSON() else { return }
        let voip = signal.t == MessageType.callOffer.rawValue
        // A call offer is delivered by a PushKit VoIP push (CallKit screen);
        // every other signal stays silent and never produces a notification.
        sendPayload?(peerId ?? self.peerId, json, !voip, voip, nil)
    }

    private func finish(error: String? = nil) {
        offerRetry?.cancel()
        offerRetry = nil
        lastAnswer = nil
        let endedPeer = peerId
        let duration = seconds
        let outgoing = isOutgoing
        let missed = !wasActive
        let hadCall = !callId.isEmpty && !endedPeer.isEmpty
        timeoutTask?.cancel()
        timeoutTask = nil
        timer?.invalidate()
        timer = nil
        CallRinger.shared.stop()
        stopConnectionWatch()
        rtcFallback?.cancel()
        rtcFallback = nil
        rtcCall?.close()
        rtcCall = nil
        usingRTC = false
        pendingAnswerSdp = nil
        audio?.stop()
        audio = nil
        audioInFlight = 0
        audioExpected = nil
        audioBuffered.removeAll()
        audioGapTask?.cancel()
        audioGapTask = nil
        onFastPolling?(false, nil)
        callId = ""
        seconds = 0
        muted = false
        speaker = false
        connectionNote = nil
        acceptWhenOffered = false
        self.error = error
        phase = .idle
        if hadCall {
            onCallEnded?(endedPeer, duration, outgoing, missed)
        }
        onCallFinished?()
    }

    // MARK: connection watch

    /// Signal-style resilience: keep the call alive through a Wi-Fi/cellular
    /// handoff, rebuild the engine when the path changes, and tell the user
    /// when audio stops flowing instead of ending the call silently.
    private func startConnectionWatch() {
        guard !monitoring else { return }
        monitoring = true
        lastAudioAt = Date()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.checkConnection() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let ok = path.status == .satisfied
                guard ok != self.pathSatisfied else { return }
                self.pathSatisfied = ok
                self.audioExpected = nil
                self.audioBuffered.removeAll()
                self.audio?.noteNetworkStress()
                self.audio?.resumeIfNeeded()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "call.path"))
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.usingRTC else { return }
                // The relay engine observes route changes itself; only WebRTC
                // needs the explicit speaker/route re-apply here.
                self.rtcCall?.setSpeaker(self.speaker)
            }
        }
    }

    private func stopConnectionWatch() {
        guard monitoring else { return }
        monitoring = false
        watchdog?.invalidate()
        watchdog = nil
        pathMonitor.cancel()
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        routeObserver = nil
        connectionNote = nil
    }

    private func checkConnection() {
        guard phase == .active, !usingRTC else { return }
        let idle = Date().timeIntervalSince(lastAudioAt ?? Date())
        if idle > 12 {
            connectionNote = "音声が届いていません。通信環境を確認してください"
            audio?.resumeIfNeeded()
        } else if idle > 4 {
            connectionNote = "接続が不安定です。再接続しています…"
        }
    }

    private func armTimeout(_ message: String) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 35_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.phase == .calling || self.phase == .incoming else { return }
            if !self.callId.isEmpty {
                self.send(CallSignal(t: MessageType.callEnd.rawValue,
                                     id: self.callId, why: "timeout"))
            }
            self.finish(error: message)
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .active else { return }
                self.seconds += 1
            }
        }
    }

    private func ensureMic(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                completion(true)
            case .denied:
                completion(false)
            case .undetermined:
                // A lock-screen answer cannot present the prompt; it is asked
                // the first time the app is used in the foreground.
                AVAudioApplication.requestRecordPermission { granted in
                    DispatchQueue.main.async { completion(granted) }
                }
            @unknown default:
                completion(false)
            }
            return
        }
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .undetermined:
            session.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        @unknown default:
            completion(false)
        }
    }
}
