import XCTest
@testable import StemCore

final class LyricsTests: XCTestCase {
    /// Whisper heard the lines a bit differently (missing words, simplified Chinese,
    /// katakana vs hiragana) and later than the LRC says (live version).
    func testAlignFollowsTheVocals() {
        let lines = ["晴天的時候", "我們去海邊", "Hello world again"]
        let heard = [
            HeardWord(text: "晴天", start: 10.0, end: 10.6),
            HeardWord(text: "的时候", start: 10.6, end: 11.5),  // simplified
            HeardWord(text: "我们", start: 15.0, end: 15.5),
            HeardWord(text: "去", start: 15.5, end: 15.8),
            // "海边" not heard
            HeardWord(text: "hello", start: 20.0, end: 20.4),
            HeardWord(text: "World", start: 20.4, end: 20.9),
            HeardWord(text: "again", start: 21.0, end: 21.5),
        ]
        let r = LyricsAligner.align(lines: lines, lrcTimes: [1000, 5000, 9000], heard: heard)
        XCTAssertEqual(r.lines.count, 3)
        // Line starts: the LRC's, moved by the offset the neighbouring heard lines agree on
        // (9 / 10 / 11 s here -> 10 s each), so the site's spacing between lines is kept.
        XCTAssertEqual(r.lines[0].t, 11000, accuracy: 50)
        XCTAssertEqual(r.lines[1].t, 15000, accuracy: 50)
        XCTAssertEqual(r.lines[2].t, 19000, accuracy: 50)
        XCTAssertEqual(r.lines[2].words.map(\.w), ["Hello", "world", "again"])
        // unheard "海邊" stays right after "去" (15.5 s), not spread into the pause
        let hai = r.lines[1].words[3]
        XCTAssertEqual(hai.w, "海")
        XCTAssertEqual(hai.t, 15800, accuracy: 20)
        XCTAssertEqual(r.lines[1].words[4].t, 16100, accuracy: 20)
        XCTAssertGreaterThan(r.matched, 0.7)
        // time never goes backwards
        let all = r.lines.flatMap(\.words).map(\.t)
        XCTAssertEqual(all, all.sorted())
    }

    func testKanaFolding() {
        let r = LyricsAligner.align(lines: ["アイドル"], lrcTimes: nil,
                                    heard: [HeardWord(text: "あいどる", start: 3, end: 4)])
        XCTAssertEqual(r.matched, 1.0, accuracy: 1e-9)
        XCTAssertEqual(r.lines[0].t, 3000, accuracy: 10)
    }

    func testNothingHeardFallsBackToLRC() {
        let r = LyricsAligner.align(lines: ["a b", "c d"], lrcTimes: [2000, 6000], heard: [])
        XCTAssertEqual(r.lines[0].t, 2000)
        XCTAssertEqual(r.lines[1].t, 6000)
        XCTAssertEqual(r.matched, 0)
    }

    func testParseLRC() {
        let p = parseLRC("[ar:x]\n[00:05.12]one\n[01:02.3][01:10.00]two")
        XCTAssertEqual(p.map(\.0), [5120, 62300, 70000])
        XCTAssertEqual(p.map(\.1), ["one", "two", "two"])
    }

    func testSimilarity() {
        XCTAssertGreaterThan(LyricsAligner.similarity("我們去海邊", "今天我们去海边玩"), 0.99)
        XCTAssertLessThan(LyricsAligner.similarity("hello world", "something else"), 0.2)
    }

    /// Whisper stamped a whole line with one instant: it is spread between its
    /// neighbours instead of piling up (the chords above it then land right).
    func testSqueezedTimestampsAreSpread() {
        var heard: [HeardWord] = []
        for (i, c) in "君が好き".enumerated() { heard.append(HeardWord(text: String(c), start: 10 + Double(i) * 0.5, end: 10.4 + Double(i) * 0.5)) }
        for c in "たとき素直に聴いて" { heard.append(HeardWord(text: String(c), start: 50, end: 50)) }
        for (i, c) in "すぐに焼く".enumerated() { heard.append(HeardWord(text: String(c), start: 50 + Double(i) * 0.4, end: 50.3 + Double(i) * 0.4)) }
        let r = LyricsAligner.align(lines: ["君が好きたとき", "素直に聴いて", "すぐに焼く"], lrcTimes: nil, heard: heard)
        let l2 = r.lines[1].words
        XCTAssertTrue((12000...49000).contains(l2.first!.t), "\(l2.map(\.t))")
        XCTAssertGreaterThan(l2.last!.t - l2.first!.t, 2000)
        XCTAssertLessThan(r.lines[0].words[4].t, 15000)  // たとき stays with its own line
    }

    /// A repeated chorus matched to the wrong repeat goes back to its LRC slot.
    func testRepeatGoesBackToItsSlot() {
        var heard: [HeardWord] = []
        for (i, c) in "愛してる".enumerated() { heard.append(HeardWord(text: String(c), start: 20 + Double(i) * 0.5, end: 20.4 + Double(i) * 0.5)) }
        let r = LyricsAligner.align(lines: ["さよなら", "愛してる", "さよなら", "愛してる"], lrcTimes: [5000, 20000, 60000, 75000], heard: heard)
        XCTAssertEqual(r.lines.map(\.t), [5000, 20000, 60000, 75000])
    }

    /// An LRC a few seconds off everywhere: every line still matches its own vocals.
    func testUniformLrcOffsetKeepsMatches() {
        var heard: [HeardWord] = []
        for (text, t) in [("あいうえお", 14.0), ("かきくけこ", 24.5), ("さしすせそ", 33.0)] {
            for (i, c) in text.enumerated() { heard.append(HeardWord(text: String(c), start: t + Double(i) * 0.5, end: t + 0.4 + Double(i) * 0.5)) }
        }
        let r = LyricsAligner.align(lines: ["あいうえお", "かきくけこ", "さしすせそ"], lrcTimes: [10000, 20000, 30000], heard: heard)
        XCTAssertEqual(r.matched, 1, accuracy: 1e-9)
        // The offset the lines agree on (4 / 4.5 / 3 s -> 4 s) moves every LRC time.
        XCTAssertEqual(r.lines.map(\.t), [14000, 24000, 34000])
    }

    /// English and Japanese inside the same lines: the Japanese pass hears the English
    /// as katakana, the English pass gets it; each lyric unit takes whichever has it.
    func testMixedLanguageLinesUseBothPasses() {
        let lines = ["Like a bird in a cage それって楽しい？", "Where's the way out? これじゃない"]
        func chars(_ s: String, _ t: Double) -> [HeardWord] {
            s.enumerated().map { HeardWord(text: String($0.element), start: t + Double($0.offset) * 0.3, end: t + 0.25 + Double($0.offset) * 0.3) }
        }
        func words(_ s: String, _ t: Double) -> [HeardWord] {
            s.split(separator: " ").enumerated().map { HeardWord(text: String($0.element), start: t + Double($0.offset) * 0.35, end: t + 0.3 + Double($0.offset) * 0.35) }
        }
        let ja = chars("ライカバードインナケージ", 20.0) + chars("それって楽しい", 22.3) + chars("ウェアズザウェイアウト", 26.5) + chars("これじゃない", 28.6)
        let en = words("like a bird in a cage", 20.0) + words("so let's", 22.4) + words("where's the way out", 26.5) + words("call ja nai", 28.6)
        let jaOnly = LyricsAligner.align(lines: lines, lrcTimes: [19670, 26060], heard: ja)
        let both = LyricsAligner.align(lines: lines, lrcTimes: [19670, 26060], heard: ja, extraHeard: en)
        XCTAssertLessThan(jaOnly.matched, 0.6)
        XCTAssertGreaterThan(both.matched, 0.95)
        XCTAssertEqual(both.lines[0].words[0].w, "Like")
        XCTAssertEqual(both.lines[0].words[0].t, 20000, accuracy: 500)
        XCTAssertEqual(both.lines[1].words[0].t, 26500, accuracy: 500)
    }

    /// LRCLIB only has the radio edit: the full song's new verse comes from what was
    /// heard, its chorus again as the lyric lines.
    func testShortVersionFilledFromWhatWasHeard() {
        func seg(_ s: String, _ t: Double) -> (text: String, words: [HeardWord]) {
            (s, s.enumerated().map { HeardWord(text: String($0.element), start: t + Double($0.offset) * 0.4, end: t + 0.35 + Double($0.offset) * 0.4) })
        }
        let heard = [seg("あいうえお", 10), seg("かきくけこ", 15), seg("さしすせそ", 40), seg("あいうえお", 60)]
        let lines = ["あいうえお", "かきくけこ"]
        let r = LyricsAligner.align(lines: lines, lrcTimes: [10000, 15000], heard: heard.flatMap(\.words))
        let out = LyricsAligner.fillUncovered(r.lines, lines: lines, heard: heard)
        XCTAssertEqual(out.map(\.text), ["あいうえお", "かきくけこ", "さしすせそ", "あいうえお"])
        XCTAssertEqual(out[0].t, 10000, accuracy: 100)
        XCTAssertEqual(out[2].t, 40000, accuracy: 100)
        XCTAssertEqual(out[3].t, 60000, accuracy: 100)
        XCTAssertEqual(out[3].words.count, 5)
    }

    /// A real song: the radio edit's LRC on the full version, a voice SenseVoice hears
    /// little of, English in Japanese lines. Was 2 % matched (the extra singing dragged
    /// the chorus 70-110 s away), so it fell back to the bare LRC times.
    func testRadioEditLrcOnTheFullVersion() throws {
        struct Seg: Decodable { var text: String; var words: [HeardWord] }
        let lrc = try JSONDecoder().decode([[LrcCell]].self, from: Data(SoutennenshokuFixture.lrc.utf8))
        let lines = lrc.map { $0[1].s }, times = lrc.map { $0[0].i }
        let ja = try JSONDecoder().decode([Seg].self, from: Data(SoutennenshokuFixture.heardJa.utf8))
        let en = try JSONDecoder().decode([Seg].self, from: Data(SoutennenshokuFixture.heardEn.utf8))
        let r = LyricsAligner.align(lines: lines, lrcTimes: times, heard: ja.flatMap(\.words), extraHeard: en.flatMap(\.words))
        XCTAssertGreaterThan(r.matched, 0.2)
        // This recording runs ~1.5-3 s behind the radio edit's LRC; the chorus stays at
        // the first chorus (not the second one, 140 s later).
        let i = lines.firstIndex { $0.hasPrefix("But you say") }!
        XCTAssertEqual(Double(r.lines[i].t), 31_000, accuracy: 1_000)
        let c = lines.firstIndex { $0.hasPrefix("Just another season") }!
        XCTAssertEqual(Double(r.lines[c].t), 62_500, accuracy: 2_000)
        XCTAssertLessThan(r.lines[19].t, 110_000)
        // The rest of the full version is filled from what was heard.
        let out = LyricsAligner.fillUncovered(r.lines, lines: lines, heard: ja.map { ($0.text, $0.words) },
                                              extraHeard: en.flatMap(\.words))
        XCTAssertGreaterThanOrEqual(out.filter { $0.t > 110_000 }.count, 5)
    }
}

/// An LRC fixture cell: a time (ms) or a line.
private struct LrcCell: Decodable {
    var i = 0, s = ""
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if let v = try? c.decode(Int.self) { i = v } else { s = try c.decode(String.self) }
    }
}
