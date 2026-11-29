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

    func testSimplifyRemovesFlicker() {
        // G#m G#m7 G#m (a beat each) E B B7(short) E, plus a lone short F# between them
        let gsm = 8 * 14 + 0, gsm7 = 8 * 14 + 6, e = 4 * 14 + 1, b = 11 * 14 + 1, b7 = 11 * 14 + 9, fs = 6 * 14 + 1
        let raw = [(t: 0.0, d: 0.4, c: gsm), (t: 0.4, d: 0.4, c: gsm7), (t: 0.8, d: 0.8, c: gsm), (t: 1.6, d: 1.6, c: e),
                   (t: 3.2, d: 0.3, c: fs), (t: 3.5, d: 2.3, c: b), (t: 5.8, d: 0.8, c: b7), (t: 6.6, d: 1.6, c: e)]
        let s = ChordRecognizer.simplify(raw, minDur: 0.6)
        XCTAssertEqual(s.map(\.c), [gsm, e, b, e])
        XCTAssertEqual(s[0].d, 1.6, accuracy: 1e-9)
        XCTAssertEqual(s.last!.t + s.last!.d, 8.2, accuracy: 1e-9)
        // a real change of quality that lasts (F# for bars, then F#m7 for bars) stays
        let fsm7 = 6 * 14 + 6
        XCTAssertEqual(ChordRecognizer.simplify([(t: 0, d: 3, c: fs), (t: 3, d: 2.7, c: fsm7)], minDur: 0.6).map(\.c), [fs, fsm7])
    }

    func testSimplifySameNotes() {
        // the bar from the screenshot: A, a short F#m7 (same A C# E), then E
        let a = 9 * 14 + 1, fsm7 = 6 * 14 + 6, e = 4 * 14 + 1
        let raw = [(t: 0.0, d: 1.56, c: a), (t: 1.56, d: 0.77, c: fsm7), (t: 2.33, d: 3.5, c: e)]
        XCTAssertEqual(ChordRecognizer.simplify(raw, minDur: 0.58, shareDur: 0.97).map(\.c), [a, e])
        // a long F#m7 after A is a real change: kept
        let long = [(t: 0.0, d: 1.56, c: a), (t: 1.56, d: 3.1, c: fsm7)]
        XCTAssertEqual(ChordRecognizer.simplify(long, minDur: 0.58, shareDur: 0.97).map(\.c), [a, fsm7])
    }

    func testHalfBars() {
        let beats = stride(from: 0.0, to: 8.0, by: 0.5).map { $0 }  // 16 beats
        XCTAssertEqual(ChordRecognizer.halfBars(beats, downbeat: 1), [0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5])
        XCTAssertEqual(ChordRecognizer.halfBars(beats, downbeat: 0).count, 8)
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

final class ChordSheetTests: XCTestCase {
    private func chord(_ ms: Int, _ name: String) -> ChordSegment {
        ChordSegment(t: Double(ms) / 1000, d: 0.5, root: 0, quality: "maj", name: name)
    }

    private func show(_ cells: [SheetCell]) -> String {
        cells.map { $0.isGap ? "[\($0.chord ?? "")]" : $0.text + ($0.chord.map { "(\($0))" } ?? "") }.joined(separator: " ")
    }

    func testChordsOnCharactersAndInPauses() {
        // The line from the screenshot: chords on characters inside words, an
        // interlude after れ gets its own cells instead of piling onto れ.
        let words = [LyricWord(t: 1000, d: 400, w: "君"), LyricWord(t: 1400, d: 300, w: "が"),
                     LyricWord(t: 1700, d: 1500, w: "前に付き合っ"), LyricWord(t: 3200, d: 600, w: "てい"),
                     LyricWord(t: 3800, d: 1200, w: "た人のこと"), LyricWord(t: 5000, d: 400, w: "僕"),
                     LyricWord(t: 5400, d: 1500, w: "に打ち明けてく"), LyricWord(t: 6900, d: 300, w: "れ"),
                     LyricWord(t: 12000, d: 900, w: "たとき")]
        let chords = [chord(950, "G#m"), chord(1450, "B"), chord(2600, "F#"), chord(4500, "F#m7"), chord(6100, "E"),
                      chord(7300, "C#m7"), chord(8100, "F#"), chord(9000, "G#m7"), chord(9900, "E"), chord(10700, "F#"),
                      chord(11500, "B"), chord(12100, "B7")]
        let cells = ChordSheet.cells(words: words, from: 1000, to: 14000, chords: chords)
        XCTAssertEqual(show(cells),
                       "君(G#m) が(B) 前 に 付 き 合(F#) っ て い た 人 の こ(F#m7) と 僕 に 打 ち 明(E) け て く れ(C#m7) [F#] [G#m7] [E] [F#] [B] た(B7) と き")
        XCTAssertEqual(cells.filter { !$0.isGap }.map(\.text).joined(), "君が前に付き合っていた人のこと僕に打ち明けてくれたとき")
    }

    func testTwoChordsOnOneCharacterMoveOn() {
        let words = [LyricWord(t: 0, d: 2000, w: "あい")]
        let cells = ChordSheet.cells(words: words, from: 0, to: 3000, chords: [chord(0, "C"), chord(300, "G")])
        XCTAssertEqual(show(cells), "あ(C) い(G)")
    }

    func testLatinKeepsSpaces() {
        let words = [LyricWord(t: 0, d: 500, w: "let"), LyricWord(t: 500, d: 500, w: "it"), LyricWord(t: 1000, d: 500, w: "be")]
        let cells = ChordSheet.cells(words: words, from: 0, to: 2000, chords: [chord(0, "C"), chord(1000, "G")])
        XCTAssertEqual(cells.filter { !$0.isGap }.map(\.text).joined(), "let it be")
        XCTAssertEqual(cells.first { $0.text == "b" }?.chord, "G")
    }
}

final class ChordChartTests: XCTestCase {
    private func seg(_ t: Double, _ d: Double, _ name: String) -> ChordSegment {
        ChordSegment(t: t, d: d, root: 0, quality: "maj", name: name)
    }

    func testBarsFromBeats() {
        // 120 BPM, downbeat on beat 0: bars every 2 s. C | C G | Am | F
        let beats = stride(from: 0.0, to: 8.0, by: 0.5).map { $0 }
        let chords = [seg(0, 3, "C"), seg(3, 1, "G"), seg(4, 2, "Am"), seg(6, 2, "F")]
        let bars = ChordChart.bars(chords, beats: beats, downbeat: 0, duration: 8)
        XCTAssertEqual(bars.map(\.chords), [["C"], ["C", "G"], ["Am"], ["F"]])
        XCTAssertEqual(bars.map(\.t), [0, 2, 4, 6])
    }

    func testSections() {
        // 2 bars intro, 4 sung, 1 quiet bar (a breath), 2 sung, 3 bars interlude, 2 sung, 2 outro
        let sung = [false, false, true, true, true, true, false, true, true, false, false, false, true, true, false, false]
        let bars = sung.enumerated().map { ChordBar(t: Double($0.offset) * 2, end: Double($0.offset + 1) * 2, chords: ["C"], vocal: $0.element) }
        let rows = ChordChart.rows(bars)
        XCTAssertEqual(rows.map(\.label), ["前奏", nil, nil, "間奏", nil, "尾奏"])
        XCTAssertEqual(rows.map(\.bars), [[0, 1], [2, 3, 4, 5], [6, 7, 8], [9, 10, 11], [12, 13], [14, 15]])
        XCTAssertEqual(rows.map(\.vocal), [false, true, true, false, true, false])
    }

    func testVocalActivity() {
        // 1 s of singing, 1 s of quiet bleed (−40 dB), 1 s of singing
        let sr = Int(AudioIO.sampleRate)
        var l = [Float](repeating: 0, count: 3 * sr)
        for i in 0..<(3 * sr) {
            let amp: Float = (i >= sr && i < 2 * sr) ? 0.003 : 0.3
            l[i] = amp * sin(Float(i) * 0.05)
        }
        let on = ChordRecognizer.vocalActivity(StereoAudio(left: l, right: l), hop: 0.1)
        XCTAssertEqual(on.count, 30)
        XCTAssertTrue(on[0..<10].allSatisfy { $0 })
        XCTAssertTrue(on[11..<19].allSatisfy { !$0 })
        XCTAssertTrue(on[20..<30].allSatisfy { $0 })
    }
}
