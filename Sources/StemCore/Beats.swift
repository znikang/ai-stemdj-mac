import CBeats
import Foundation

/// Tempo and beat grid of a song, from its drums stem (beats.json in the song folder).
public struct BeatInfo: Codable {
    public var bpm: Double
    public var downbeat: Int
    public var beats: [Double]
}

public enum Beats {
    /// Beat tracking on a (drums) stem. nil when no steady beat is found.
    public static func track(_ audio: StereoAudio) -> BeatInfo? {
        let n = audio.count
        guard n > 0 else { return nil }
        var mono = [Float](repeating: 0, count: n)
        for i in 0..<n { mono[i] = 0.5 * (audio.left[i] + audio.right[i]) }
        var bpm = 0.0
        var downbeat: Int32 = 0
        let cap = 4096
        var beats = [Double](repeating: 0, count: cap)
        let count = mono.withUnsafeBufferPointer { m in
            beats.withUnsafeMutableBufferPointer { b in
                stemdj_track_beats(m.baseAddress, Int64(n), AudioIO.sampleRate, b.baseAddress, Int32(cap), &bpm, &downbeat)
            }
        }
        guard count >= 4, bpm > 0 else { return nil }
        return BeatInfo(bpm: bpm, downbeat: Int(downbeat), beats: Array(beats.prefix(min(Int(count), cap))))
    }
}
