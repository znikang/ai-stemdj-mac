import CoreML
import Foundation
import XCTest

@testable import StemCore

/// The whole chord path on a synthesized band: audio -> C++ CQT -> Core ML BTC ->
/// one chord per half bar -> key -> bars -> 前奏 / 尾奏 rows (what the app does after
/// separating, minus the separation itself).
final class ChordsEndToEndTests: XCTestCase {
    /// A plucked note: a few harmonics, decaying.
    private func pluck(_ out: inout [Float], at t0: Double, midi: Int, gain: Float, length: Double) {
        let sr = AudioIO.sampleRate
        let f = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
        let s0 = Int(t0 * sr), n = Int(length * sr)
        for i in 0..<n where s0 + i < out.count {
            let t = Double(i) / sr
            let env = Float(exp(-t * 2.2) * min(1.0, t * 200))
            var v = 0.0
            for (h, a) in [(1.0, 1.0), (2.0, 0.5), (3.0, 0.3), (4.0, 0.15)] { v += a * sin(2 * .pi * f * h * t) }
            out[s0 + i] += gain * env * Float(v)
        }
    }

    func testProgressionEndToEnd() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pkg = here.appendingPathComponent("../../Resources/ChordModel.mlpackage").standardizedFileURL
        guard FileManager.default.fileExists(atPath: pkg.path) else { throw XCTSkip("no ChordModel.mlpackage") }
        let model = try ChordRecognizer(modelURL: try MLModel.compileModel(at: pkg), computeUnits: .cpuOnly)

        // 120 BPM, 4/4, one chord per bar (2 s): C G Am F, four times = 32 s.
        let prog: [(name: String, notes: [Int], bass: Int)] = [
            ("C", [60, 64, 67], 36), ("G", [55, 59, 62], 43), ("Am", [57, 60, 64], 45), ("F", [53, 57, 60], 41),
        ]
        let bars = 16, barLen = 2.0
        let duration = Double(bars) * barLen
        var band = [Float](repeating: 0, count: Int(duration * AudioIO.sampleRate))
        for b in 0..<bars {
            let c = prog[b % 4]
            for beat in 0..<4 {
                let t = Double(b) * barLen + Double(beat) * 0.5
                for n in c.notes { pluck(&band, at: t, midi: n, gain: 0.08, length: 0.5) }
                if beat % 2 == 0 { pluck(&band, at: t, midi: c.bass, gain: 0.15, length: 1.0) }
            }
        }
        let beats = stride(from: 0.0, to: duration, by: 0.5).map { $0 }

        var r = try model.recognize(StereoAudio(left: band, right: band), beats: beats, downbeat: 0)
        print("end to end:", r.chords.map { "\($0.name)@\(String(format: "%.1f", $0.t))" }.joined(separator: " "), "key:", r.key.map { "\($0)" } ?? "-")

        // singing only in bars 4..<12 -> 4 bars 前奏, 8 sung, 4 bars 尾奏
        var voice = [Float](repeating: 0, count: band.count)
        for i in Int(8 * AudioIO.sampleRate)..<Int(24 * AudioIO.sampleRate) {
            voice[i] = 0.2 * Float(sin(2 * .pi * 330 * Double(i) / AudioIO.sampleRate))
        }
        r.vocalHop = 0.1
        r.vocal = ChordRecognizer.vocalActivity(StereoAudio(left: voice, right: voice), hop: 0.1)

        let chart = ChordChart.bars(r.chords, beats: beats, downbeat: 0, duration: duration) { r.singing(from: $0, to: $1) }
        XCTAssertEqual(chart.count, bars)
        let want = (0..<bars).map { [prog[$0 % 4].name] }
        let right = zip(chart, want).filter { $0.chords == $1 }.count
        print("end to end: \(right)/\(bars) bars right:", chart.map { $0.chords.joined(separator: " ") }.joined(separator: " | "))
        XCTAssertGreaterThanOrEqual(right, 14, "bars: \(chart.map(\.chords))")
        XCTAssertTrue(["C", "Am"].contains(r.key?.name ?? ""), "key: \(String(describing: r.key))")

        let rows = ChordChart.rows(chart)
        XCTAssertEqual(rows.map(\.label), ["前奏", nil, nil, "尾奏"])
        XCTAssertEqual(rows.map(\.bars.count), [4, 4, 4, 4])
    }
}
