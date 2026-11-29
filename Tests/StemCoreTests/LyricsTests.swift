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
        XCTAssertEqual(r.lines[0].t, 10000, accuracy: 50)          // from the vocals, not the LRC
        XCTAssertEqual(r.lines[1].t, 15000, accuracy: 50)
        XCTAssertEqual(r.lines[2].t, 20000, accuracy: 50)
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
}
