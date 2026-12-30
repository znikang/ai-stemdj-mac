import Combine
import Foundation
import StemCore

/// The model can be exercised without opening an audio device in tests.
protocol StemPlayback: AnyObject {
    var isPlaying: Bool { get }
    var position: Double { get }
    var duration: Double { get }
    var muted: [Bool] { get set }
    var solo: [Bool] { get set }
    var volume: [Float] { get set }
    func load(_ urls: [URL]) throws
    func play()
    func pause()
    func stop()
    func seek(to seconds: Double)
}

extension StemPlayer: StemPlayback {}

/// UI-facing wrapper around StemPlayer for the selected song.
@MainActor
final class PlayerModel: ObservableObject {
    @Published private(set) var songID: String?
    @Published private(set) var isPlaying = false
    @Published var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var muted = [Bool](repeating: false, count: 6) { didSet { player.muted = muted } }
    @Published var solo = [Bool](repeating: false, count: 6) { didSet { player.solo = solo } }
    @Published var volume = [Float](repeating: 1, count: 6) { didSet { player.volume = volume } }
    @Published var error: String?

    private let player: any StemPlayback
    private var loaded: [URL] = []
    private var timer: AnyCancellable?
    private var scrubbing = false

    init(player: any StemPlayback = StemPlayer()) {
        self.player = player
        timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, !self.scrubbing else { return }
            if self.player.isPlaying != self.isPlaying { self.isPlaying = self.player.isPlaying }
            if self.isPlaying { self.position = self.player.position }
        }
    }

    func open(_ song: Song, files: [URL]) {
        // Same song: only again if its tracks changed (the guitar split just finished).
        guard songID != song.id || files != loaded else { return }
        // Invalidate retained SwiftUI bindings before changing track layout.
        songID = nil
        isPlaying = false
        scrubbing = false
        do {
            try player.load(files)
            loaded = files
            duration = player.duration
            position = 0
            muted = Array(repeating: false, count: files.count)
            solo = Array(repeating: false, count: files.count)
            volume = Array(repeating: 1, count: files.count)
            error = nil
            // Publish readiness only after every per-track array is resized.
            songID = song.id
        } catch {
            self.error = error.localizedDescription
            songID = nil
            loaded = []
            duration = 0
            position = 0
        }
    }

    func close() {
        player.stop()
        songID = nil
        isPlaying = false
        scrubbing = false
    }

    func togglePlay() {
        if player.isPlaying { player.pause() } else { player.play() }
        isPlaying = player.isPlaying
        position = player.position
    }

    func beginScrub() { scrubbing = true }

    func endScrub() {
        player.seek(to: position)
        scrubbing = false
    }

    func seek(to t: Double) {
        position = t
        player.seek(to: t)
    }

    func toggleMute(_ i: Int) { if muted.indices.contains(i) { muted[i].toggle() } }
    func toggleSolo(_ i: Int) { if solo.indices.contains(i) { solo[i].toggle() } }

    /// SwiftUI may retain a slider/toggle's old Binding after its row leaves
    /// the tree. Check both the index and file identity on EVERY get and set;
    /// a valid old index must not edit a different song or shifted guitar.
    func matchesTrack(at index: Int, file: URL) -> Bool {
        songID != nil && loaded.indices.contains(index) && loaded[index] == file
    }

    func isMuted(at index: Int, file: URL) -> Bool {
        matchesTrack(at: index, file: file) && muted.indices.contains(index) && muted[index]
    }

    func setMuted(_ value: Bool, at index: Int, file: URL) {
        guard matchesTrack(at: index, file: file), muted.indices.contains(index) else { return }
        muted[index] = value
    }

    func isSolo(at index: Int, file: URL) -> Bool {
        matchesTrack(at: index, file: file) && solo.indices.contains(index) && solo[index]
    }

    func setSolo(_ value: Bool, at index: Int, file: URL) {
        guard matchesTrack(at: index, file: file), solo.indices.contains(index) else { return }
        solo[index] = value
    }

    func volume(at index: Int, file: URL) -> Double {
        guard matchesTrack(at: index, file: file), volume.indices.contains(index) else { return 1 }
        return Double(volume[index])
    }

    func setVolume(_ value: Double, at index: Int, file: URL) {
        guard matchesTrack(at: index, file: file), volume.indices.contains(index), value.isFinite else { return }
        volume[index] = Float(min(1, max(0, value)))
    }

    /// Stems currently audible (for "export what I hear").
    var audible: [Int] {
        guard songID != nil else { return [] }
        let anySolo = solo.contains(true)
        return muted.indices.filter { anySolo ? (solo.indices.contains($0) && solo[$0]) : !muted[$0] }
    }
}
