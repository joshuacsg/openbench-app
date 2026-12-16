import Foundation

/// A fixed bank rather than one sound resource per character. Neighbouring
/// keys vary slightly in pitch and impact texture, even on the same row.
enum KeyClick: Int, CaseIterable, Sendable {
    case low, mid, high, bright, modifier, navigation, delete, enter, space

    static func character(_ character: Character) -> Self {
        switch (character.asciiValue ?? 0) % 4 {
        case 0: return .low
        case 1: return .mid
        case 2: return .high
        default: return .bright
        }
    }

    private var pitch: Double {
        switch self {
        case .low: return 0.96
        case .mid: return 1
        case .high: return 1.04
        case .bright: return 1.08
        case .modifier: return 0.88
        case .navigation: return 1.12
        case .delete: return 0.93
        case .enter: return 0.81
        case .space: return 0.69
        }
    }

    static let sampleRate = 24_000

    /// A short switch snap followed by the bottom-out of the keycap.
    /// Inharmonic resonances decay separately. Wider caps have a lower
    /// body resonance and a more pronounced stabilizer rebound.
    func samples() -> [Int16] {
        let count = Self.sampleRate * 36 / 1000
        let scale = pitch
        let wide = self == .space || self == .enter || self == .delete
        var seed = UInt32(rawValue + 1)
        var previous = 0.0
        var baseline = 0.0
        var wave = [Double]()
        wave.reserveCapacity(count)
        var peak = 0.0
        for frame in 0..<count {
            let t = Double(frame) / Double(Self.sampleRate)
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Double(seed) / Double(UInt32.max) - 0.5
            let snap = (noise - previous) * exp(-t / 0.0012)
            previous = noise

            let impact = max(0, t - 0.0022 / scale)
            let phase = 2 * Double.pi * impact * scale
            let body = 0.65 * sin(phase * 640) * exp(-impact / 0.0058)
                + 0.46 * sin(phase * 1460) * exp(-impact / 0.0034)
                + 0.28 * sin(phase * 3230) * exp(-impact / 0.0017)
            let rebound = max(0, impact - 0.0046)
            let rattle = (wide ? 0.28 : 0.09) * sin(2 * .pi * 2120 * rebound)
                * exp(-rebound / 0.002)
            let fade = min(1, Double(count - 1 - frame) / 48)
            let signal = snap * min(1, t / 0.0002) + body + rattle
            // Remove DC and sub-bass before the final 2 ms taper.
            baseline += 0.02 * (signal - baseline)
            let value = (signal - baseline) * fade
            wave.append(value)
            peak = max(peak, abs(value))
        }
        let gain = 0.42 * Double(Int16.max) / max(peak, 0.001)
        return wave.map { Int16(($0 * gain).rounded()) }
    }

    /// Mono PCM WAV for System Sound Services.
    func wav() -> Data {
        let pcm = samples()
        let bytes = pcm.count * 2
        var data = Data(capacity: 44 + bytes)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + bytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // channels
        append(UInt32(Self.sampleRate))
        append(UInt32(Self.sampleRate * 2))
        append(UInt16(2)) // block alignment
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(bytes))
        for sample in pcm { append(sample) }
        return data
    }
}

#if os(iOS)
import AudioToolbox

/// System sounds follow the ringer switch without owning an audio session
/// or requiring a visible UIInputView. Never queue late clicks during setup.
@MainActor
final class KeyClicks {
    static let shared = KeyClicks()
    var isMuted = false

    private var sounds: Bank?
    private var preparing = false
    private init() {}

    func prepare() {
        guard sounds == nil, !preparing else { return }
        preparing = true
        Task {
            sounds = await Task.detached(priority: .userInitiated) { Bank() }.value
            preparing = false
        }
    }

    func play(_ click: KeyClick) {
        guard !isMuted, let id = sounds?.ids[click] else { return }
        AudioServicesPlaySystemSound(id)
    }

    private final class Bank: Sendable {
        let ids: [KeyClick: SystemSoundID]

        init() {
            // Keep the files available for the lifetime of the IDs. Fixed
            // filenames bound disk use across launches, even after a crash.
            let directory = FileManager.default.temporaryDirectory
            var ids = [KeyClick: SystemSoundID]()
            for click in KeyClick.allCases {
                let url = directory.appendingPathComponent("fastport-key-\(click.rawValue).wav")
                do {
                    try click.wav().write(to: url, options: .atomic)
                    var id: SystemSoundID = 0
                    if AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr {
                        ids[click] = id
                    }
                } catch {
                    // Feedback is optional. Never block input on a file error.
                    continue
                }
            }
            self.ids = ids
        }

        deinit {
            for id in ids.values { AudioServicesDisposeSystemSoundID(id) }
        }
    }
}
#endif
