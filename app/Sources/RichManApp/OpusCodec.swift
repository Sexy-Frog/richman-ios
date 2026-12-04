import Foundation

/// Thin Swift wrapper around the vendored Opus encoder/decoder. Opus is the
/// codec Signal uses; 40 ms frames at 24 kbps mono are noticeably clearer than
/// 4-bit ADPCM and carry in-band FEC plus native packet-loss concealment.
final class OpusCodec {
    private let handle: OpaquePointer
    let frameSamples: Int

    init?(sampleRate: Int = 48_000, bitrate: Int = 40_000) {
        guard let handle = tenki_opus_create(
            Int32(sampleRate), Int32(bitrate)
        ) else { return nil }
        self.handle = handle
        self.frameSamples = Int(tenki_opus_frame_samples(handle))
        guard frameSamples > 0 else {
            tenki_opus_destroy(handle)
            return nil
        }
    }

    deinit {
        tenki_opus_destroy(handle)
    }

    func encode(_ pcm: [Int16]) -> Data? {
        guard !pcm.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: 1500)
        let written = pcm.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { destination in
                tenki_opus_encode(
                    handle,
                    source.baseAddress,
                    Int32(source.count),
                    destination.baseAddress,
                    Int32(destination.count)
                )
            }
        }
        guard written > 0 else { return nil }
        return Data(out.prefix(Int(written)))
    }

    /// `fec: true` asks Opus to synthesize the previous packet's last frame
    /// from the in-band FEC carried by `data` (used after a sequence gap).
    func decode(_ data: Data, fec: Bool = false) -> [Int16]? {
        var pcm = [Int16](repeating: 0, count: frameSamples * 3)
        let produced = data.withUnsafeBytes { raw -> Int32 in
            pcm.withUnsafeMutableBufferPointer { destination in
                tenki_opus_decode(
                    handle,
                    raw.bindMemory(to: UInt8.self).baseAddress,
                    Int32(data.count),
                    destination.baseAddress,
                    Int32(destination.count),
                    fec ? 1 : 0
                )
            }
        }
        guard produced > 0 else { return nil }
        return Array(pcm.prefix(Int(produced)))
    }

    /// Native Opus packet-loss concealment for a missing frame.
    func conceal() -> [Int16]? {
        var pcm = [Int16](repeating: 0, count: frameSamples)
        let produced = pcm.withUnsafeMutableBufferPointer { destination in
            tenki_opus_decode(
                handle, nil, 0,
                destination.baseAddress, Int32(destination.count), 1
            )
        }
        guard produced > 0 else { return nil }
        return Array(pcm.prefix(Int(produced)))
    }
}
