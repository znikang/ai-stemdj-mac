import Foundation
import SwiftUI
import XCTest
@testable import StemDJMac

@MainActor
final class PlayerModelTests: XCTestCase {
    private func song(_ id: String) -> Song {
        Song(id: id, title: id, sourcePath: "/test/\(id)/source.wav")
    }

    private func files(_ id: String, split: Bool) -> [URL] {
        let names = split ? ["drums", "bass", "other", "vocals", "guitar1", "guitar2", "piano"]
                          : ["drums", "bass", "other", "vocals", "guitar", "piano"]
        return names.map { URL(fileURLWithPath: "/test/\(id)/\($0).wav") }
    }

    private func volumeBinding(_ model: PlayerModel, index: Int, file: URL) -> Binding<Double> {
        Binding(get: { model.volume(at: index, file: file) },
                set: { model.setVolume($0, at: index, file: file) })
    }

    func testRetainedSeventhRowBindingAfterReturningToSixTracks() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let seven = files("a", split: true)
        model.open(song("a"), files: seven)
        let volume = volumeBinding(model, index: 6, file: seven[6])
        let mute = Binding(get: { model.isMuted(at: 6, file: seven[6]) },
                           set: { model.setMuted($0, at: 6, file: seven[6]) })
        let solo = Binding(get: { model.isSolo(at: 6, file: seven[6]) },
                           set: { model.setSolo($0, at: 6, file: seven[6]) })
        volume.wrappedValue = 0.4
        mute.wrappedValue = true
        solo.wrappedValue = true

        model.open(song("a"), files: files("a", split: false))
        // SwiftUI can still call these closures after removing the old row.
        XCTAssertEqual(volume.wrappedValue, 1)
        XCTAssertFalse(mute.wrappedValue)
        XCTAssertFalse(solo.wrappedValue)
        volume.wrappedValue = 0.2
        mute.wrappedValue = true
        solo.wrappedValue = true
        XCTAssertEqual(model.volume, Array(repeating: 1, count: 6))
        XCTAssertEqual(model.muted, Array(repeating: false, count: 6))
        XCTAssertEqual(model.solo, Array(repeating: false, count: 6))
    }

    func testNewSeventhRowIsSafeBeforeAndAfterGuitarSplitLoads() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let seven = files("a", split: true)
        model.open(song("a"), files: files("a", split: false))
        let volume = volumeBinding(model, index: 6, file: seven[6])
        XCTAssertEqual(volume.wrappedValue, 1)
        volume.wrappedValue = 0.2
        XCTAssertEqual(model.volume.count, 6)
        model.open(song("a"), files: seven)
        volume.wrappedValue = 0.5
        XCTAssertEqual(model.volume[6], 0.5)
    }

    func testOldValidIndexCannotChangeAnotherSong() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let a = files("a", split: false), b = files("b", split: false)
        model.open(song("a"), files: a)
        let old = volumeBinding(model, index: 0, file: a[0])
        model.open(song("b"), files: b)
        model.setVolume(0.3, at: 0, file: b[0])
        old.wrappedValue = 0.8
        model.setMuted(true, at: 0, file: a[0])
        model.setSolo(true, at: 0, file: a[0])
        XCTAssertEqual(model.volume[0], 0.3, accuracy: 0.0001)
        XCTAssertFalse(model.muted[0])
        XCTAssertFalse(model.solo[0])
    }

    func testShiftedGuitarIndexCannotControlDifferentFile() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let six = files("a", split: false)
        model.open(song("a"), files: six)
        let old = volumeBinding(model, index: 4, file: six[4])
        model.open(song("a"), files: files("a", split: true))
        old.wrappedValue = 0
        XCTAssertEqual(model.volume[4], 1)
        XCTAssertFalse(model.matchesTrack(at: 4, file: six[4]))
    }

    func testClosingForGameInvalidatesControlsUntilReopened() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let tracks = files("a", split: true)
        model.open(song("a"), files: tracks)
        let old = volumeBinding(model, index: 6, file: tracks[6])
        model.close()
        XCTAssertEqual(old.wrappedValue, 1)
        old.wrappedValue = 0
        XCTAssertEqual(model.volume[6], 1)
        XCTAssertTrue(model.audible.isEmpty)
        model.open(song("a"), files: tracks)
        XCTAssertTrue(model.matchesTrack(at: 6, file: tracks[6]))
        XCTAssertEqual(model.volume.count, 7)
    }

    func testFailedLoadLeavesNoActiveOldBinding() async {
        let backend = FakeStemPlayback()
        let model = PlayerModel(player: backend)
        let a = files("a", split: true)
        model.open(song("a"), files: a)
        let old = volumeBinding(model, index: 6, file: a[6])
        backend.failNextLoad = true
        model.open(song("b"), files: files("b", split: false))
        XCTAssertNil(model.songID)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.duration, 0)
        XCTAssertEqual(old.wrappedValue, 1)
        old.wrappedValue = 0
        XCTAssertEqual(model.volume[6], 1)
        model.open(song("b"), files: files("b", split: false))
        XCTAssertEqual(model.songID, "b")
        XCTAssertNil(model.error)
    }

    func testIndividuallyShortArraysAndInvalidIndicesAreSafe() async {
        let model = PlayerModel(player: FakeStemPlayback())
        let tracks = files("a", split: true)
        model.open(song("a"), files: tracks)
        model.volume = []
        model.muted = [false]
        model.solo = [true]
        for index in [-1, 6, Int.max] {
            XCTAssertEqual(model.volume(at: index, file: tracks[6]), 1)
            XCTAssertFalse(model.isMuted(at: index, file: tracks[6]))
            XCTAssertFalse(model.isSolo(at: index, file: tracks[6]))
            model.setVolume(0.2, at: index, file: tracks[6])
            model.setMuted(true, at: index, file: tracks[6])
            model.setSolo(true, at: index, file: tracks[6])
            model.toggleMute(index)
            model.toggleSolo(index)
        }
        XCTAssertEqual(model.audible, [0])
        XCTAssertTrue(model.volume.isEmpty)
    }

    func testVolumeValidationAndPlaybackGains() async {
        let backend = FakeStemPlayback()
        let model = PlayerModel(player: backend)
        let tracks = files("a", split: false)
        model.open(song("a"), files: tracks)
        model.setVolume(-1, at: 0, file: tracks[0])
        XCTAssertEqual(backend.volume[0], 0)
        model.setVolume(2, at: 0, file: tracks[0])
        XCTAssertEqual(backend.volume[0], 1)
        model.setVolume(.nan, at: 0, file: tracks[0])
        XCTAssertEqual(backend.volume[0], 1)
        model.setMuted(true, at: 0, file: tracks[0])
        model.setSolo(true, at: 1, file: tracks[1])
        XCTAssertTrue(backend.muted[0])
        XCTAssertTrue(backend.solo[1])
        XCTAssertEqual(model.audible, [1])
    }
}

private final class FakeStemPlayback: StemPlayback {
    var isPlaying = false
    var position = 0.0
    var duration = 10.0
    var muted: [Bool] = []
    var solo: [Bool] = []
    var volume: [Float] = []
    var failNextLoad = false

    func load(_ urls: [URL]) throws {
        isPlaying = false
        if failNextLoad {
            failNextLoad = false
            throw NSError(domain: "PlayerModelTests", code: 1)
        }
    }
    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false }
    func seek(to seconds: Double) { position = seconds }
}
