import Foundation

/// A basic original exercise with sample-aligned ground truth, independent of
/// both separation models and onset estimation. No imported music is used.
public enum DrumVerification {
    public static let sampleRate = 44_100
    public static let duration = 12.0
    public static var chart: DrumChart {
        DrumChart(duration: duration, notes: (0..<16).map {
            DrumNote(time: 2 + Double($0) * 0.5, lane: $0.isMultiple(of: 2) ? .kick : .snare)
        }, source: "synthetic-drum-verification-v1")
    }

    public static func wavData() -> Data {
        var samples = Array(repeating: 0.0, count: Int(duration * Double(sampleRate)))
        var noise: UInt32 = 0x51EAD123
        for note in chart.notes {
            let start = Int((note.time * Double(sampleRate)).rounded())
            for i in 0..<Int(0.24 * Double(sampleRate)) {
                let t = Double(i) / Double(sampleRate)
                noise = noise &* 1664525 &+ 1013904223
                let random = Double(noise) / Double(UInt32.max) * 2 - 1
                let attack = min(1, t / 0.001)
                let value: Double
                if note.lane == .kick {
                    let phase = 2 * Double.pi * (48 * t + 52 * 0.022 * (1 - exp(-t / 0.022)))
                    value = attack * (0.72 * sin(phase) * exp(-t / 0.045)
                                     + 0.12 * random * exp(-t / 0.003))
                } else {
                    value = attack * (0.52 * random * exp(-t / 0.035)
                                     + 0.18 * sin(2 * Double.pi * 180 * t) * exp(-t / 0.025))
                }
                samples[start + i] += value
            }
        }
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
        func u16(_ value: UInt16) { var n = value.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var n = value.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        ascii("RIFF"); u32(36 + bytes); ascii("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        ascii("data"); u32(bytes)
        for sample in samples {
            let pcm = Int16((max(-1, min(1, sample)) * 32767).rounded())
            u16(UInt16(bitPattern: pcm))
        }
        return data
    }
}
