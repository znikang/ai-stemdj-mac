import Foundation
import SwiftUI
import XCTest
import StemCore
@testable import StemDJMac

@MainActor
final class DrumGameModelTests: XCTestCase {
    private func setup(notes: [DrumNote]) -> (DrumGameModel, TestDrumAudio, TestUptime) {
        let audio = TestDrumAudio(), clock = TestUptime()
        let model = DrumGameModel(audioFactory: { _ in audio }, uptime: { clock.value }, automaticTicks: false)
        model.configure(chart: DrumChart(duration: 10, notes: notes), source: URL(fileURLWithPath: "/test/audio.wav"))
        model.start()
        return (model, audio, clock)
    }

    func testLongIntroReportsWaitThenAllowsFirstNote() async {
        let (model, audio, _) = setup(notes: [DrumNote(time: 6, lane: .kick)])
        audio.deviceCurrentTime = 104; audio.currentTime = 1
        model.tick()
        XCTAssertEqual(model.waitingForFirstNote ?? -1, 5, accuracy: 1e-9)
        XCTAssertTrue(model.session.results.allSatisfy { $0 == nil })
        audio.currentTime = 6; model.tick()
        XCTAssertNil(model.waitingForFirstNote)
        model.hit(.kick)
        XCTAssertEqual(model.session.lastHit?.judgement, .perfect)
    }

    func testSkipIntroSeeksAudioAndKeepsFirstNotePlayable() async {
        let (model, audio, _) = setup(notes: [DrumNote(time: 6, lane: .kick)])
        model.configure(chart: DrumChart(duration: 10, notes: [DrumNote(time: 6, lane: .kick)]),
                        source: URL(fileURLWithPath: "/test/audio.wav"))
        model.offsetMS = 150
        XCTAssertTrue(model.canSkipIntro)
        model.skipIntro()
        XCTAssertEqual(audio.currentTime, 3, accuracy: 1e-9)
        XCTAssertEqual(model.countdown, 3)
        XCTAssertEqual(model.displayTime, 2.85, accuracy: 1e-9)
        model.hit(.kick)
        XCTAssertEqual(model.session.strayHits, 0)
        audio.deviceCurrentTime = 107; audio.currentTime = 6.15
        model.tick(); model.hit(.kick)
        XCTAssertEqual(model.session.lastHit?.judgement, .perfect)
        XCTAssertEqual(model.session.count(.miss), 0)
    }

    func testSkipIntroDoesNotSkipOpeningNotesOrSeekWhilePlaying() async {
        let (model, audio, _) = setup(notes: [DrumNote(time: 1, lane: .kick)])
        XCTAssertFalse(model.canSkipIntro)
        model.skipIntro()
        XCTAssertEqual(audio.currentTime, 0)
    }

    func testVisualAndJudgementUseTheSamePositiveAndNegativeCalibration() async {
        for offset in [-150.0, 0, 150] {
            let (model, audio, _) = setup(notes: [DrumNote(time: 1, lane: .kick)])
            model.offsetMS = offset
            audio.deviceCurrentTime = 105
            audio.currentTime = 1 + offset / 1000
            model.tick()
            XCTAssertEqual(model.displayTime, 1, accuracy: 1e-9)
            model.hit(.kick)
            XCTAssertEqual(model.session.lastHit?.judgement, .perfect)
            XCTAssertEqual(model.session.lastHit?.error ?? 1, 0, accuracy: 1e-9)
        }
    }

    func testInputUsesEventTimeInsteadOfDelayedUIProcessingTime() async {
        let (model, audio, clock) = setup(notes: [DrumNote(time: 1, lane: .kick)])
        audio.deviceCurrentTime = 105
        audio.currentTime = 1.12
        clock.value = 1001.12
        model.hit(.kick, eventUptime: 1001)
        XCTAssertEqual(model.session.lastHit?.judgement, .perfect)
        XCTAssertEqual(model.session.lastHit?.error ?? 1, 0, accuracy: 1e-9)
    }

    func testMissOnAnotherLaneDoesNotImmediatelyEraseHitFeedback() async {
        let (model, audio, clock) = setup(notes: [DrumNote(time: 1, lane: .kick), DrumNote(time: 1.02, lane: .snare)])
        audio.deviceCurrentTime = 105; audio.currentTime = 1
        model.hit(.kick)
        let hitID = model.lastFeedback?.id
        audio.currentTime = 1.2; clock.value += 0.2
        model.tick()
        XCTAssertEqual(model.lastFeedback?.id, hitID)
        XCTAssertEqual(model.lastFeedback?.judgement, .perfect)
        XCTAssertEqual(model.laneFeedback[.snare]?.judgement, .miss)
        XCTAssertEqual(model.session.count(.miss), 1)
    }

    func testStrayMissAndSuccessfulHitHaveDistinctFeedback() async {
        let (model, audio, clock) = setup(notes: [DrumNote(time: 1, lane: .kick)])
        audio.deviceCurrentTime = 105; audio.currentTime = 1
        model.hit(.snare)
        let stray = model.lastFeedback
        XCTAssertEqual(stray?.title, "空打")
        XCTAssertEqual(model.session.strayHits, 1)
        audio.currentTime = 1.2; clock.value += 1
        model.tick()
        let miss = model.lastFeedback
        XCTAssertEqual(miss?.title, "MISS")
        XCTAssertNotEqual(stray?.color, miss?.color)
        model.start(); audio.deviceCurrentTime += 4; audio.currentTime = 1
        model.hit(.kick)
        XCTAssertEqual(model.lastFeedback?.title, "PERFECT")
        XCTAssertNotEqual(model.lastFeedback?.color, miss?.color)
        XCTAssertNotEqual(model.lastFeedback?.color, stray?.color)
    }

    func testEarlyAndLateFeedbackHasSignedTimingError() async {
        for delta in [-0.07, 0.07] {
            let (model, audio, _) = setup(notes: [DrumNote(time: 1, lane: .kick)])
            audio.deviceCurrentTime = 105; audio.currentTime = 1 + delta
            model.hit(.kick)
            XCTAssertEqual(model.lastFeedback?.judgement, .good)
            XCTAssertEqual(model.lastFeedback?.error ?? 99, delta, accuracy: 1e-9)
            XCTAssertTrue(model.lastFeedback?.detail.contains(delta < 0 ? "早了" : "晚了") == true)
        }
    }

    func testPausedCalibrationAndResumeDoNotJumpBackToRawClock() async {
        let (model, audio, _) = setup(notes: [DrumNote(time: 5, lane: .kick)])
        audio.deviceCurrentTime = 105; audio.currentTime = 2
        model.tick(); model.pause()
        model.offsetMS = 100
        XCTAssertEqual(model.displayTime, 1.9, accuracy: 1e-9)
        model.toggle()
        XCTAssertEqual(model.displayTime, 1.9, accuracy: 1e-9)
        audio.deviceCurrentTime += 2.1
        audio.currentTime = 2.1
        model.tick()
        XCTAssertEqual(model.displayTime, 2, accuracy: 1e-9)
    }

    func testInputsDuringCountdownDoNotCountAsStrays() async {
        let (model, _, _) = setup(notes: [DrumNote(time: 1, lane: .kick)])
        model.hit(.kick)
        XCTAssertEqual(model.session.strayHits, 0)
        XCTAssertNil(model.lastFeedback)
    }
}

private final class TestUptime { var value = 1000.0 }

private final class TestDrumAudio: DrumAudioPlayback {
    var currentTime = 0.0
    var deviceCurrentTime = 100.0
    var duration = 10.0
    var isPlaying = false
    func prepareToPlay() -> Bool { true }
    func play(atTime time: Double) -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false; currentTime = 0 }
}
