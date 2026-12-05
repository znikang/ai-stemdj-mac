import Combine
import Foundation
import StemCore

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

    private let player = StemPlayer()
    private var loaded: [URL] = []
    private var timer: AnyCancellable?
    private var scrubbing = false

    init() {
        timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, !self.scrubbing else { return }
            if self.player.isPlaying != self.isPlaying { self.isPlaying = self.player.isPlaying }
            if self.isPlaying { self.position = self.player.position }
        }
    }

    func open(_ song: Song, files: [URL]) {
        // Same song: only again if its tracks changed (the guitar split just finished).
        guard songID != song.id || files != loaded else { return }
        do {
            try player.load(files)
            songID = song.id
            loaded = files
            duration = player.duration
            position = 0
            muted = Array(repeating: false, count: files.count)
            solo = Array(repeating: false, count: files.count)
            volume = Array(repeating: 1, count: files.count)
            error = nil
        } catch {
            self.error = error.localizedDescription
            songID = nil
        }
    }

    func close() {
        player.stop()
        songID = nil
        isPlaying = false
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

    func toggleMute(_ i: Int) { muted[i].toggle() }
    func toggleSolo(_ i: Int) { solo[i].toggle() }

    /// Stems currently audible (for "export what I hear").
    var audible: [Int] {
        let anySolo = solo.contains(true)
        return muted.indices.filter { anySolo ? solo[$0] : !muted[$0] }
    }
}
