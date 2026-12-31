import XCTest
@testable import StemCore

final class DrumVerificationTests: XCTestCase {
    func testReferenceHasSixteenSampleAlignedHitsAndPerfectScore() {
        let chart = DrumVerification.chart
        XCTAssertEqual(chart.source, "synthetic-drum-verification-v1")
        XCTAssertEqual(chart.notes.count, 16)
        var session = DrumGameSession(chart: chart)
        for (index, note) in chart.notes.enumerated() {
            XCTAssertEqual(note.time, 2 + Double(index) * 0.5)
            XCTAssertEqual(note.lane, index.isMultiple(of: 2) ? .kick : .snare)
            XCTAssertEqual(session.hit(lane: note.lane, at: note.time), .perfect)
        }
        session.finish()
        XCTAssertEqual(session.score, 16000)
        XCTAssertEqual(session.count(.miss), 0)
    }

    func testWaveHasSilenceBeforeExactReferenceAndBothDrumsAreAudible() {
        let data = DrumVerification.wavData()
        XCTAssertEqual(String(data: data.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(data.count, 44 + Int(DrumVerification.duration) * DrumVerification.sampleRate * 2)
        func sample(_ i: Int) -> Int16 {
            let offset = 44 + i * 2
            return Int16(bitPattern: UInt16(data[offset]) | UInt16(data[offset + 1]) << 8)
        }
        for i in 0..<(2 * DrumVerification.sampleRate) { XCTAssertEqual(sample(i), 0) }
        for note in DrumVerification.chart.notes {
            let start = Int(note.time * Double(DrumVerification.sampleRate))
            let peak = (start..<(start + 1000)).map { abs(Int(sample($0))) }.max() ?? 0
            XCTAssertGreaterThan(peak, 1000)
        }
    }
}
