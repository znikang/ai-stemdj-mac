import XCTest
@testable import StemCore

final class DrumDifficultyTests: XCTestCase {
    private var source: DrumChart {
        DrumChart(duration: 10, notes: (0..<40).flatMap { index in
            DrumLane.allCases.map { DrumNote(time: 1 + Double(index) * 0.1, lane: $0, velocity: 0.4, inferred: $0 == .openHat) }
        }, source: "test-recording")
    }

    func testHardPreservesCompleteOriginalChart() {
        let result = DrumDifficulty.hard.chart(from: source)
        XCTAssertEqual(result.notes, source.notes)
        XCTAssertEqual(result.source, source.source)
    }

    func testLevelsHaveNestedNotesAndNeverMoveOrRelabelThem() {
        let easy = DrumDifficulty.easy.chart(from: source), medium = DrumDifficulty.medium.chart(from: source)
        XCTAssertLessThan(easy.notes.count, medium.notes.count)
        XCTAssertLessThan(medium.notes.count, source.notes.count)
        XCTAssertTrue(easy.notes.allSatisfy { medium.notes.contains($0) })
        XCTAssertTrue(medium.notes.allSatisfy { source.notes.contains($0) })
        XCTAssertEqual(easy.duration, source.duration)
        XCTAssertEqual(medium.duration, source.duration)
        XCTAssertTrue(easy.notes.allSatisfy { DrumDifficulty.easy.lanes.contains($0.lane) })
        XCTAssertTrue(medium.notes.allSatisfy { DrumDifficulty.medium.lanes.contains($0.lane) })
    }

    func testSimplificationBoundsPerLaneRollDensity() {
        for (difficulty, gap) in [(DrumDifficulty.easy, 0.28), (.medium, 0.14)] {
            let chart = difficulty.chart(from: source)
            for lane in difficulty.lanes {
                let notes = chart.notes.filter { $0.lane == lane }
                for (a, b) in zip(notes, notes.dropFirst()) { XCTAssertGreaterThanOrEqual(b.time - a.time, gap - 1e-9) }
            }
        }
    }

    func testEmptySourceAndKnownVerificationStayValid() {
        for difficulty in DrumDifficulty.allCases {
            XCTAssertTrue(difficulty.chart(from: DrumChart(duration: 12, notes: [])).notes.isEmpty)
            XCTAssertEqual(difficulty.chart(from: DrumVerification.chart).notes, DrumVerification.chart.notes)
        }
    }
}
