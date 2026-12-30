import XCTest
@testable import StemCore

final class DrumGameTests: XCTestCase {
    private func chart(_ notes: [DrumNote]) -> DrumChart { DrumChart(duration: 10, notes: notes) }

    func testEightIndependentSimultaneousHits() {
        var game = DrumGameSession(chart: chart(DrumLane.allCases.map { DrumNote(time: 1, lane: $0) }))
        for lane in DrumLane.allCases { XCTAssertEqual(game.hit(lane: lane, at: 1), .perfect) }
        XCTAssertEqual(game.score, 8000)
        XCTAssertEqual(game.maxCombo, 8)
        XCTAssertEqual(game.accuracy, 1)
    }

    func testNearestNoteAndNoDoubleScoring() {
        var game = DrumGameSession(chart: chart([DrumNote(time: 1, lane: .snare), DrumNote(time: 1.2, lane: .snare)]))
        XCTAssertEqual(game.hit(lane: .snare, at: 1.19), .perfect)
        XCTAssertEqual(game.results[0], .miss)
        XCTAssertEqual(game.results[1], .perfect)
        XCTAssertNil(game.hit(lane: .snare, at: 1.20))
        XCTAssertEqual(game.score, 1000)
        XCTAssertEqual(game.strayHits, 1)
        XCTAssertEqual(game.combo, 0)
    }

    func testTimingWindowsAndWrongLane() {
        for (delta, expected) in [(0.02, DrumJudgement.perfect), (0.045, .perfect), (0.07, .good), (0.09, .good), (0.12, .ok), (0.14, .ok)] {
            var game = DrumGameSession(chart: chart([DrumNote(time: 1, lane: .kick)]))
            XCTAssertEqual(game.hit(lane: .kick, at: 1 + delta), expected)
        }
        var game = DrumGameSession(chart: chart([DrumNote(time: 1, lane: .kick)]))
        XCTAssertNil(game.hit(lane: .snare, at: 1))
        XCTAssertEqual(game.hit(lane: .kick, at: 1), .perfect)
        XCTAssertEqual(game.accuracy, 0.5)
    }

    func testMissesAndFinishAreIdempotent() {
        var game = DrumGameSession(chart: chart([DrumNote(time: 1, lane: .kick), DrumNote(time: 2, lane: .snare)]))
        XCTAssertEqual(game.advance(to: 1.15), 1)
        XCTAssertEqual(game.recentMisses, [0])
        XCTAssertEqual(game.advance(to: 1.16), 0)
        XCTAssertTrue(game.recentMisses.isEmpty)
        game.finish(); game.finish()
        XCTAssertEqual(game.count(.miss), 2)
        XCTAssertEqual(game.judgedCount, 2)
        XCTAssertEqual(game.score, 0)
    }

    func testInvalidTimesAndFreshSession() {
        let c = chart([DrumNote(time: .nan, lane: .kick), DrumNote(time: -.infinity, lane: .kick),
                       DrumNote(time: -1, lane: .kick), DrumNote(time: 12, lane: .kick), DrumNote(time: 1, lane: .kick)])
        XCTAssertEqual(c.notes.count, 1)
        var game = DrumGameSession(chart: c)
        XCTAssertNil(game.hit(lane: .kick, at: .nan))
        XCTAssertEqual(game.strayHits, 0)
        _ = game.hit(lane: .kick, at: 1)
        game = DrumGameSession(chart: c)
        XCTAssertEqual(game.score, 0)
        XCTAssertEqual(game.judgedCount, 0)
        XCTAssertEqual(game.results.count, 1)
    }

    func testPortableChartRoundTrip() throws {
        let c = chart([DrumNote(time: 2, lane: .ride, velocity: 0.5, inferred: true), DrumNote(time: 1, lane: .kick)])
        let copy = try JSONDecoder().decode(DrumChart.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(copy.notes, c.notes)
        XCTAssertEqual(copy.notes[0].time, 1)
    }

    func testComparisonUsesCommonFamiliesAndOneToOneMatching() {
        let a = [DrumNote(time: 1, lane: .ride), DrumNote(time: 2, lane: .openHat), DrumNote(time: 3, lane: .kick)]
        let b = [DrumNote(time: 1.02, lane: .crash), DrumNote(time: 1.03, lane: .ride),
                 DrumNote(time: 2.01, lane: .closedHat), DrumNote(time: 3, lane: .snare)]
        let c = DrumComparison(a, b)
        XCTAssertEqual(c.matched, 2)
        XCTAssertEqual(c.agreement, 4.0 / 7)
        XCTAssertEqual(DrumComparison([], []).agreement, 0)
    }

    func testPracticeIsExplicitAndUsesAllLanes() {
        let c = DrumChart.practice(beats: (0..<32).map { Double($0) * 0.5 }, duration: 16, dense: true)
        XCTAssertEqual(Set(c.notes.map(\.lane)), Set(DrumLane.allCases))
        XCTAssertEqual(c.source, "beat-grid-practice")
        XCTAssertTrue(zip(c.notes, c.notes.dropFirst()).allSatisfy { $0.time <= $1.time })
    }

    func testSharedClockCalibrationAndTimestampDelay() {
        XCTAssertEqual(DrumTiming.chartTime(audioTime: 1.2, offsetMS: 200), 1, accuracy: 1e-9)
        XCTAssertEqual(DrumTiming.chartTime(audioTime: 0.8, offsetMS: -200), 1, accuracy: 1e-9)
        XCTAssertEqual(DrumTiming.inputTime(audioTime: 1.2, offsetMS: 100, eventUptime: 9.9, observedUptime: 10), 1, accuracy: 1e-9)
        XCTAssertEqual(DrumTiming.inputTime(audioTime: 1.2, offsetMS: 100, eventUptime: 11, observedUptime: 10), 1.1, accuracy: 1e-9)
        XCTAssertEqual(DrumTiming.inputTime(audioTime: 1.2, offsetMS: 100, eventUptime: .nan, observedUptime: 10), 1.1, accuracy: 1e-9)
    }
}
