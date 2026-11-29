import CoreML
import Foundation
import XCTest

@testable import StemCore

final class ChordsTests: XCTestCase {
    func testNames() {
        // class = root * 14 + quality index (min, maj, dim, aug, min6, maj6, min7, minmaj7, maj7, 7, dim7, hdim7, sus2, sus4)
        XCTAssertEqual(ChordRecognizer.name(0 * 14 + 1, flats: false), "C")
        XCTAssertEqual(ChordRecognizer.name(9 * 14 + 0, flats: false), "Am")
        XCTAssertEqual(ChordRecognizer.name(1 * 14 + 6, flats: false), "C#m7")
        XCTAssertEqual(ChordRecognizer.name(1 * 14 + 6, flats: true), "Dbm7")
        XCTAssertEqual(ChordRecognizer.name(7 * 14 + 9, flats: false), "G7")
        XCTAssertEqual(ChordRecognizer.name(11 * 14 + 11, flats: false), "Bm7b5")
        XCTAssertEqual(ChordRecognizer.name(169, flats: false), "")
    }

    private func seg(_ t: Double, _ d: Double, _ root: Int, _ q: Int) -> (t: Double, d: Double, c: Int) {
        (t, d, root * 14 + q)
    }

    func testKey() {
        // C  G  Am  F  -> C major
        let pop = [seg(0, 2, 0, 1), seg(2, 2, 7, 1), seg(4, 2, 9, 0), seg(6, 2, 5, 1)]
        XCTAssertEqual(ChordRecognizer.key(pop + pop)?.name, "C")
        // Am Dm E Am -> A minor
        let minor = [seg(0, 2, 9, 0), seg(2, 2, 2, 0), seg(4, 2, 4, 1), seg(6, 4, 9, 0)]
        XCTAssertEqual(ChordRecognizer.key(minor + minor)?.name, "Am")
        // Bb F Gm Eb -> Bb major, spelled with flats
        let flat = [seg(0, 2, 10, 1), seg(2, 2, 5, 1), seg(4, 2, 7, 0), seg(6, 2, 3, 1)]
        let k = ChordRecognizer.key(flat + flat)
        XCTAssertEqual(k?.name, "Bb")
        XCTAssertEqual(ChordRecognizer.named(flat).chords.map(\.name), ["Bb", "F", "Gm", "Eb"])
    }

    /// Fake log-probabilities: class `c` for frames in [t0, t1).
    private func logp(_ spans: [(Double, Double, Int)], frames: Int) -> [[Float]] {
        (0..<frames).map { i in
            let t = ChordRecognizer.frameTime(i)
            let c = spans.first { t >= $0.0 && t < $0.1 }?.2 ?? 169
            var row = [Float](repeating: -10, count: ChordRecognizer.classes)
            row[c] = 0
            return row
        }
    }

    func testOneChordPerBeat() {
        // 120 BPM; C for 4 s, G after, with a 1-frame blip of Am inside the C (beat sync removes it).
        let beats = stride(from: 0.0, to: 8.0, by: 0.5).map { $0 }
        var lp = logp([(0, 4, 1), (4, 8, 7 * 14 + 1)], frames: 86)
        lp[20] = lp[20].map { _ in -10 }
        lp[20][9 * 14] = 0
        let s = ChordRecognizer.segments(lp, beats: beats, duration: 8)
        XCTAssertEqual(s.map(\.c), [1, 7 * 14 + 1])
        XCTAssertEqual(s[0].t, 0, accuracy: 1e-9)
        XCTAssertEqual(s[1].t, 4, accuracy: 1e-9)  // the change lands on the beat
        XCTAssertEqual(s[1].t + s[1].d, 8, accuracy: 1e-9)
    }

    func testWithoutBeats() {
        let lp = logp([(0, 3, 1), (3, 6, 5 * 14 + 1)], frames: 64)
        let s = ChordRecognizer.segments(lp, beats: nil, duration: 6)
        XCTAssertEqual(s.map(\.c), [1, 5 * 14 + 1])
        XCTAssertEqual(s[1].t, 3, accuracy: 0.1)
    }

    func testFrameTimes() {
        // 108 frames per 10 s chunk, 2048 / 22050 s apart inside a chunk.
        XCTAssertEqual(ChordRecognizer.frameTime(0), 0)
        XCTAssertEqual(ChordRecognizer.frameTime(1), 2048.0 / 22050.0, accuracy: 1e-12)
        XCTAssertEqual(ChordRecognizer.frameTime(108), 10)
        XCTAssertEqual(ChordRecognizer.frameTime(109), 10 + 2048.0 / 22050.0, accuracy: 1e-12)
    }

    /// The Core ML model (Resources/ChordModel.mlpackage) against PyTorch on one
    /// 10 s window of BTC's example song (features from our C++ CQT).
    func testModelMatchesPyTorch() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pkg = here.appendingPathComponent("../../Resources/ChordModel.mlpackage").standardizedFileURL
        guard FileManager.default.fileExists(atPath: pkg.path) else { throw XCTSkip("no ChordModel.mlpackage") }
        struct Fixture: Decodable { var feature: [[Float]]; var expected: [Int] }
        let fx = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: here.appendingPathComponent("chord_fixture.json")))
        let compiled = try MLModel.compileModel(at: pkg)
        let model = try MLModel(contentsOf: compiled)
        let input = try MLMultiArray(shape: [1, 108, 144], dataType: .float32)
        let p = input.dataPointer.bindMemory(to: Float.self, capacity: 108 * 144)
        for i in 0..<108 { for b in 0..<144 { p[i * 144 + b] = fx.feature[i][b] } }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["feature": input]))
        let logits = try XCTUnwrap(out.featureValue(for: "logits")?.multiArrayValue)
        let s1 = logits.strides[1].intValue, s2 = logits.strides[2].intValue
        let lp = logits.dataPointer.bindMemory(to: Float.self, capacity: logits.count)
        var agree = 0
        for i in 0..<108 {
            var best = 0
            for c in 1..<170 where lp[i * s1 + c * s2] > lp[i * s1 + best * s2] { best = c }
            if best == fx.expected[i] { agree += 1 }
        }
        print("Core ML vs PyTorch: \(agree)/108 frames agree")
        XCTAssertGreaterThanOrEqual(agree, 103)
    }
}
