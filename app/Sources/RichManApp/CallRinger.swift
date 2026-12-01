import Foundation
import AVFoundation
import AudioToolbox

/// Ringtone and ringback for calls that happen while the app is in the
/// foreground. Background/locked calls are rung by CallKit itself.
///
/// The tone is generated into the caches directory at first use, so the app
/// carries no audio asset and the file never leaves the device.
@MainActor
final class CallRinger {
    static let shared = CallRinger()

    private var player: AVAudioPlayer?
    private var vibrateTimer: Timer?
    private var mode: Mode = .off

    private enum Mode: String {
        case off
        case incoming = "ring"
        case outgoing = "ringback"
    }

    func startIncoming() {
        start(.incoming, vibrate: true)
    }

    func startOutgoing() {
        start(.outgoing, vibrate: false)
    }

    func stop() {
        mode = .off
        player?.stop()
        player = nil
        vibrateTimer?.invalidate()
        vibrateTimer = nil
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation
        )
    }

    private func start(_ next: Mode, vibrate: Bool) {
        guard mode != next else { return }
        stop()
        mode = next
        guard let url = toneURL(for: next),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        // Ambient keeps the silent switch meaningful; a call in the foreground
        // should not blast a ringtone in a meeting.
        try? AVAudioSession.sharedInstance().setCategory(
            .ambient, mode: .default, options: [.mixWithOthers]
        )
        try? AVAudioSession.sharedInstance().setActive(true)
        player.numberOfLoops = -1
        player.volume = next == .incoming ? 0.7 : 0.35
        player.play()
        self.player = player
        if vibrate {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) {
                _ in AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
            vibrateTimer = timer
        }
    }

    // MARK: tone generation

    private func toneURL(for mode: Mode) -> URL? {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0]
        let url = base.appendingPathComponent("\(mode.rawValue).wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let samples = mode == .incoming
            ? makeWav(segments: [(440, 0.45), (480, 0.45), (0, 1.1)])
            : makeWav(segments: [(420, 0.7), (0, 1.6)])
        guard let samples else { return nil }
        do {
            try samples.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            return nil
        }
    }

    /// Builds a 16-bit mono 44.1 kHz WAV from (frequency, seconds) segments.
    private func makeWav(segments: [(Double, Double)]) -> Data? {
        let rate = 44_100.0
        var pcm = Data()
        for (frequency, seconds) in segments {
            let count = Int(rate * seconds)
            for i in 0..<count {
                let value: Int16
                if frequency <= 0 {
                    value = 0
                } else {
                    let t = Double(i) / rate
                    // Slight amplitude envelope avoids clicks at segment edges.
                    let fade = min(1.0, min(t / 0.02, (seconds - t) / 0.02))
                    let wave = sin(2 * .pi * frequency * t)
                    value = Int16(max(-1, min(1, wave * 0.55 * fade)) * 32_000)
                }
                withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var out = Data()
        func put(_ text: String) { out.append(Data(text.utf8)) }
        func put32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        func put16(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        put("RIFF")
        put32(UInt32(36 + pcm.count))
        put("WAVEfmt ")
        put32(16)
        put16(1)             // PCM
        put16(1)             // mono
        put32(UInt32(rate))
        put32(UInt32(rate) * 2)
        put16(2)
        put16(16)
        put("data")
        put32(UInt32(pcm.count))
        out.append(pcm)
        return out
    }
}
