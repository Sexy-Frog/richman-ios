import Foundation
import AVFoundation
import RichManCore

/// Captures microphone audio, resamples to the negotiated voice rate, encodes
/// 100 ms IMA-ADPCM chunks and plays incoming chunks.
///
/// The audio session lives here: it is configured once, kept active for the
/// whole call, and every route change (speaker, headset, Bluetooth, call
/// interruption) re-applies the chosen output. `AVAudioEngine` can stop when
/// the route or sample rate changes, so the engine is restarted automatically
/// instead of leaving the call silent.
enum CallCodec: String {
    case adpcm
    case opus
}

final class CallAudioEngine {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let chunkSamples: Int
    private let codec: CallCodec
    private let opus: OpusCodec?
    private var batchFrames = 1
    private var batch: [Data] = []
    private var converter: AVAudioConverter?
    /// Arrival spacing of one wire packet (batch), used to decay the jitter
    /// target after a quiet period.
    private let packetDuration: Double

    private let lock = NSLock()
    private var pending: [Int16] = []
    private var muted = false
    private var queuedBuffers = 0
    private var running = false
    private var playing = false
    /// Adaptive playback start threshold in decoded frames (two wire packets
    /// minimum). `minPrebuffer`/`maxPrebuffer` are computed from the batch
    /// size so ADPCM and Opus use the same time-based target.
    private var prebuffer = 4
    private var minPrebuffer: Int { max(4, batchFrames * 2) }
    private var maxPrebuffer: Int { max(12, batchFrames * 6) }
    private var jitterScore = 0
    private var stablePackets = 0
    private var lastPcm: [Int16] = []

    var onChunk: ((Data) -> Void)?
    /// Reports the real output route after a speaker toggle or a route change.
    var onSpeakerChange: ((Bool) -> Void)?
    /// Reports that the session was interrupted / restored.
    var onInterruption: ((Bool) -> Void)?

    private var wantsSpeaker = false
    private var tapInstalled = false
    private var observers: [NSObjectProtocol] = []

    init(rate: Int, codec: CallCodec = .adpcm) {
        self.format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(rate),
            channels: 1,
            interleaved: true
        )!
        if codec == .opus, let opus = OpusCodec(sampleRate: rate) {
            self.codec = .opus
            self.opus = opus
            // One 20 ms frame per packet. Single-frame packets let Opus
            // in-band FEC recover the exact lost frame and keep PLC aligned;
            // 50 small packets/s is cheap on direct HTTPS.
            self.chunkSamples = max(1, opus.frameSamples)
            self.batchFrames = 1
        } else {
            self.codec = .adpcm
            self.opus = nil
            self.chunkSamples = max(1, rate * 60 / 1000)
            self.batchFrames = 1
        }
        self.packetDuration = Double(chunkSamples * batchFrames) / Double(rate)
        self.prebuffer = max(4, self.batchFrames * 2)
    }

    // MARK: session

    func start(speaker: Bool) throws {
        wantsSpeaker = speaker
        try configureSession()
        try startEngine()
        observeSession()
        applySpeaker(speaker, retry: true)
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // HFP is the call route; A2DP has no microphone and switching to it
        // mid-call was causing silent/robotic audio on Bluetooth headsets.
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetoothHFP]
        )
        try? session.setPreferredSampleRate(format.sampleRate)
        try? session.setPreferredOutputNumberOfChannels(1)
        // Keep the I/O block small; the default can be 20-25 ms on some
        // routes, which is pure added mouth-to-ear latency.
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setPreferredInputNumberOfChannels(1)
        try session.setActive(true)
    }

    private func startEngine() throws {
        let input = engine.inputNode
        // Apple's voice-processing chain gives the same echo cancellation,
        // noise suppression and gain control Signal gets from WebRTC. It must
        // be enabled before the input format is read.
        try? input.setVoiceProcessingEnabled(true)
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw NSError(domain: "RichManCall", code: 1)
        }
        self.converter = converter

        if tapInstalled { input.removeTap(onBus: 0) }
        input.installTap(onBus: 0, bufferSize: 512, format: inputFormat) {
            [weak self] buffer, _ in
            self?.capture(buffer)
        }
        tapInstalled = true

        if player.engine == nil {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        engine.prepare()
        try engine.start()
        player.play()
        lock.lock()
        running = true
        lock.unlock()
    }

    /// `deactivateSession: false` leaves the shared AVAudioSession active for
    /// WebRTC when the relay path hands media over to it.
    func stop(deactivateSession: Bool = true) {
        lock.lock()
        running = false
        playing = false
        pending.removeAll()
        queuedBuffers = 0
        lock.unlock()
        stopObservers()
        if engine.isRunning {
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            tapInstalled = false
            player.stop()
            engine.stop()
        }
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation
            )
        }
    }

    // MARK: speaker

    func setSpeaker(_ value: Bool) {
        wantsSpeaker = value
        applySpeaker(value, retry: true)
    }

    private func applySpeaker(_ value: Bool, retry: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.overrideOutputAudioPort(value ? .speaker : .none)
        } catch {
            guard retry else { return }
            // The route may still be settling right after CallKit activates
            // or a headset is plugged in. Try once more shortly after.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                [weak self] in
                self?.applySpeaker(value, retry: false)
            }
            return
        }
        publishRoute()
    }

    /// True when the current output is the built-in speaker.
    var isSpeaker: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .builtInSpeaker
        }
    }

    private func publishRoute() {
        let speaker = isSpeaker
        DispatchQueue.main.async { [weak self] in
            self?.onSpeakerChange?(speaker)
        }
    }

    // MARK: observation

    private func observeSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleRouteChange()
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.rebuild()
        })
    }

    private func stopObservers() {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    private func handleRouteChange() {
        // A route or sample-rate change can silently stop the engine. Restart
        // it and re-apply the output the user picked.
        if running, !engine.isRunning {
            rebuild()
            return
        }
        if running { applySpeaker(wantsSpeaker, retry: true) }
        publishRoute()
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[
            AVAudioSessionInterruptionTypeKey
        ] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return }
        switch type {
        case .began:
            lock.lock(); playing = false; lock.unlock()
            player.pause()
            DispatchQueue.main.async { [weak self] in
                self?.onInterruption?(true)
            }
        case .ended:
            let options = (note.userInfo?[
                AVAudioSessionInterruptionOptionKey
            ] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            guard options.contains(.shouldResume) else { return }
            rebuild()
            DispatchQueue.main.async { [weak self] in
                self?.onInterruption?(false)
            }
        @unknown default:
            break
        }
    }

    private func rebuild() {
        guard running else { return }
        player.stop()
        engine.stop()
        lock.lock(); playing = false; queuedBuffers = 0; lock.unlock()
        do {
            try configureSession()
            try startEngine()
            applySpeaker(wantsSpeaker, retry: true)
        } catch {
            // Keep the observers; the next route change or resume retries.
        }
    }

    // MARK: audio

    func setMuted(_ value: Bool) {
        lock.lock()
        muted = value
        lock.unlock()
    }

    /// Schedule a decoded chunk. A small prebuffer absorbs Tor jitter before
    /// playback starts; a deep backlog drops new frames instead of growing
    /// latency without bound.
    func enqueue(_ data: Data) {
        if codec == .opus {
            if let pcm = opus?.decode(data) { play(pcm) }
        } else {
            play(Adpcm.decode(data))
        }
    }

    /// How many codec frames one wire packet carries (2 for Opus batching).
    var framesPerPacket: Int { batchFrames }
    /// True when the payload is the length-prefixed frame batch format.
    var isBatched: Bool { batchFrames > 1 }

    /// Recover the previous packet's last frame from the in-band FEC carried
    /// by `data`. Returns true when the decoder produced audio.
    @discardableResult
    func recover(_ data: Data) -> Bool {
        guard codec == .opus, let pcm = opus?.decode(data, fec: true),
              !pcm.isEmpty else { return false }
        play(pcm)
        return true
    }

    /// Packet-loss concealment: when one or more frames never arrive, let
    /// Opus synthesize the missing cadence (or fade the last ADPCM frame).
    func conceal(count: Int = 1) {
        let repeats = max(1, min(count, 8))
        if codec == .opus {
            for _ in 0..<repeats {
                if let pcm = opus?.conceal() { play(pcm) }
            }
            return
        }
        lock.lock()
        let last = lastPcm
        lock.unlock()
        guard !last.isEmpty else { return }
        var faded = last
        for i in 0..<faded.count {
            faded[i] = Int16(Double(faded[i]) * 0.55)
        }
        for _ in 0..<repeats { play(faded) }
    }

    /// Called when a packet was late, duplicated or reordered. Grow the
    /// playback target so the next burst does not underrun.
    func noteNetworkStress() {
        lock.lock()
        jitterScore = min(jitterScore + 2, 12)
        let target = minPrebuffer + (jitterScore / 3) * batchFrames
        prebuffer = min(maxPrebuffer, max(prebuffer, target))
        stablePackets = 0
        lock.unlock()
    }

    /// Called for each in-order packet. Slowly shrink the target after a long
    /// stable stretch, but never below two packets.
    func noteStablePacket() {
        lock.lock()
        stablePackets += 1
        let needed = max(50, Int(10.0 / max(packetDuration, 0.02)))
        if stablePackets >= needed {
            stablePackets = 0
            jitterScore = max(0, jitterScore - 1)
            let target = minPrebuffer + (jitterScore / 3) * batchFrames
            prebuffer = max(minPrebuffer, min(maxPrebuffer, target))
        }
        lock.unlock()
    }

    /// Resume playback after an interruption, route change or network handoff.
    func resumeIfNeeded() {
        guard running else { return }
        if !engine.isRunning { rebuild() }
        lock.lock()
        playing = false
        queuedBuffers = 0
        prebuffer = minPrebuffer
        jitterScore = 0
        stablePackets = 0
        lock.unlock()
        applySpeaker(wantsSpeaker, retry: true)
    }

    private func play(_ pcm: [Int16]) {
        guard !pcm.isEmpty else { return }
        lock.lock()
        let backlog = queuedBuffers
        lock.unlock()
        if backlog >= maxPrebuffer + 4 {
            // The queue is already far behind real time. Throw it away and
            // rebuild the prebuffer rather than adding another second of lag.
            player.stop()
            lock.lock()
            queuedBuffers = 0
            playing = false
            lock.unlock()
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(pcm.count)
        ) else { return }
        buffer.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress,
                  let channel = buffer.int16ChannelData?[0] else { return }
            channel.update(from: base, count: pcm.count)
        }
        lock.lock()
        lastPcm = pcm
        queuedBuffers += 1
        let start = !playing && queuedBuffers >= prebuffer
        if start { playing = true }
        lock.unlock()
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedBuffers = max(0, self.queuedBuffers - 1)
            self.lock.unlock()
        }
        if start { player.play() }
    }

    /// Length-prefixed frame batch: [u16 count][u16 len][frame]...
    static func pack(_ frames: [Data]) -> Data {
        var out = Data()
        var count = UInt16(frames.count).bigEndian
        withUnsafeBytes(of: &count) { out.append(contentsOf: $0) }
        for frame in frames {
            var length = UInt16(frame.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(frame)
        }
        return out
    }

    static func unpack(_ data: Data) -> [Data]? {
        guard data.count >= 2 else { return nil }
        var cursor = data.startIndex
        func readU16() -> UInt16? {
            guard data.distance(from: cursor, to: data.endIndex) >= 2 else {
                return nil
            }
            let hi = UInt16(data[cursor])
            let lo = UInt16(data[data.index(after: cursor)])
            cursor = data.index(cursor, offsetBy: 2)
            return (hi << 8) | lo
        }
        guard let count = readU16(), count > 0, count <= 16 else { return nil }
        var frames: [Data] = []
        for _ in 0..<count {
            guard let length = readU16(), length > 0,
                  data.distance(from: cursor, to: data.endIndex) >= Int(length)
            else { return nil }
            let end = data.index(cursor, offsetBy: Int(length))
            frames.append(Data(data[cursor..<end]))
            cursor = end
        }
        return frames
    }

    // MARK: capture

    private func capture(_ buffer: AVAudioPCMBuffer) {
        guard let converter, running else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return
        }

        var error: NSError?
        var supplied = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0,
              let channel = output.int16ChannelData?[0] else { return }

        let samples = UnsafeBufferPointer(
            start: channel, count: Int(output.frameLength)
        )
        // Take the codec work out of the lock: Opus encoding on the capture
        // thread must not block the playback path's queue bookkeeping.
        lock.lock()
        if muted {
            // Signal's WebRTC sender keeps the RTP cadence while muted (DTX /
            // comfort noise). Dropping packets here made the peer's jitter
            // buffer grow and stretched the PLC tail, so send encoded silence.
            pending.append(contentsOf: repeatElement(0, count: samples.count))
        } else {
            pending.append(contentsOf: samples)
        }
        var work: [[Int16]] = []
        while pending.count >= chunkSamples {
            work.append(Array(pending.prefix(chunkSamples)))
            pending.removeFirst(chunkSamples)
        }
        lock.unlock()
        guard !work.isEmpty else { return }

        var chunks: [Data] = []
        for chunk in work {
            if codec == .opus, let encoded = opus?.encode(chunk) {
                batch.append(encoded)
                if batch.count >= batchFrames {
                    chunks.append(Self.pack(batch))
                    batch.removeAll(keepingCapacity: true)
                }
            } else if codec == .adpcm {
                chunks.append(Adpcm.encode(chunk))
            }
        }
        for chunk in chunks { onChunk?(chunk) }
    }
}
