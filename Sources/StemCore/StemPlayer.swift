import AVFoundation
import Foundation

/// Plays the stems of one song in sync (one AVAudioPlayerNode per stem, all
/// started at the same host time), with per-stem mute / solo / volume.
public final class StemPlayer {
    private let engine = AVAudioEngine()
    private var nodes: [AVAudioPlayerNode] = []
    private var files: [AVAudioFile] = []
    private var startFrame: AVAudioFramePosition = 0
    private var generation = 0
    public private(set) var isPlaying = false
    public private(set) var length: AVAudioFramePosition = 0
    public var sampleRate: Double { files.first?.processingFormat.sampleRate ?? 44100 }

    public var muted: [Bool] = [] { didSet { applyGains() } }
    public var solo: [Bool] = [] { didSet { applyGains() } }
    public var volume: [Float] = [] { didSet { applyGains() } }

    public init() {}

    /// Loads stem files (WAV). Stops playback.
    public func load(_ urls: [URL]) throws {
        stop()
        for n in nodes { engine.detach(n) }
        nodes = []
        files = try urls.map { try AVAudioFile(forReading: $0) }
        length = files.map(\.length).min() ?? 0
        for f in files {
            let n = AVAudioPlayerNode()
            engine.attach(n)
            engine.connect(n, to: engine.mainMixerNode, format: f.processingFormat)
            nodes.append(n)
        }
        muted = Array(repeating: false, count: files.count)
        solo = Array(repeating: false, count: files.count)
        volume = Array(repeating: 1, count: files.count)
        startFrame = 0
        if !engine.isRunning { try engine.start() }
    }

    /// Current position in seconds.
    public var position: Double {
        guard let n = nodes.first else { return 0 }
        if isPlaying, let nt = n.lastRenderTime, let pt = n.playerTime(forNodeTime: nt) {
            return Double(min(length, startFrame + pt.sampleTime)) / sampleRate
        }
        return Double(startFrame) / sampleRate
    }

    public var duration: Double { Double(length) / sampleRate }

    public func play() {
        guard !nodes.isEmpty, !isPlaying else { return }
        if startFrame >= length { startFrame = 0 }
        if !engine.isRunning { try? engine.start() }
        generation += 1
        let gen = generation
        let frames = AVAudioFrameCount(length - startFrame)
        for (n, f) in zip(nodes, files) {
            n.scheduleSegment(f, startingFrame: startFrame, frameCount: frames, at: nil) { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.generation == gen, self.isPlaying else { return }
                    // reached the end
                    if self.position >= self.duration - 0.05 { self.stop(); self.startFrame = 0 }
                }
            }
        }
        // Start every node at the same moment, slightly in the future.
        let start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.05))
        for n in nodes { n.play(at: start) }
        isPlaying = true
    }

    public func pause() {
        guard isPlaying else { return }
        startFrame = AVAudioFramePosition(position * sampleRate)
        generation += 1
        for n in nodes { n.stop() }
        isPlaying = false
    }

    public func stop() {
        generation += 1
        for n in nodes { n.stop() }
        isPlaying = false
    }

    public func seek(to seconds: Double) {
        let wasPlaying = isPlaying
        if wasPlaying { stop() }
        startFrame = max(0, min(length, AVAudioFramePosition(seconds * sampleRate)))
        if wasPlaying { play() }
    }

    private func applyGains() {
        let anySolo = solo.contains(true)
        for (i, n) in nodes.enumerated() {
            let audible = anySolo ? (i < solo.count && solo[i]) : !(i < muted.count && muted[i])
            n.volume = audible ? (i < volume.count ? volume[i] : 1) : 0
        }
    }
}
