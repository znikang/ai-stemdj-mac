import CBeats
import CoreML
import Foundation

/// One chord of a song (chords.json in the song folder, also sent to the phones).
public struct ChordSegment: Codable, Equatable, Sendable {
    public var t: Double       // start, seconds
    public var d: Double       // duration, seconds
    public var root: Int       // 0 = C … 11 = B, -1 = no chord
    public var quality: String // BTC quality: maj, min, 7, maj7, min7, sus4, … ("" for no chord)
    public var name: String    // as shown: "C#m7", "Bb", "" for no chord
}

public struct SongKey: Codable, Equatable, Sendable {
    public var tonic: Int      // 0 = C … 11 = B
    public var minor: Bool
    public var name: String    // "Am", "Eb"
}

public struct SongChords: Codable, Equatable, Sendable {
    public var source = "btc"
    public var key: SongKey?
    public var chords: [ChordSegment]
    /// Singing or not, every `vocalHop` seconds, from the vocals stem (nil in older files).
    public var vocalHop: Double?
    public var vocal: [Bool]?
    public init(key: SongKey?, chords: [ChordSegment], vocalHop: Double? = nil, vocal: [Bool]? = nil) {
        self.key = key
        self.chords = chords
        self.vocalHop = vocalHop
        self.vocal = vocal
    }

    /// Share of the time in [a, b) with singing; nil when unknown.
    public func singing(from a: Double, to b: Double) -> Double? {
        guard let v = vocal, let hop = vocalHop, hop > 0, b > a else { return nil }
        let i0 = max(0, Int(a / hop)), i1 = min(v.count, Int((b / hop).rounded(.up)))
        guard i1 > i0 else { return 0 }
        return Double(v[i0..<i1].filter { $0 }.count) / Double(i1 - i0)
    }

    /// Index of the chord at `seconds`.
    public func index(at seconds: Double) -> Int? {
        chords.lastIndex { $0.t <= seconds }
    }
}

/// BTC chord recognition (Park et al., ISMIR 2019, MIT licence) on Core ML:
/// log-CQT features (C++, same numbers as librosa) -> 170 chord classes per
/// 10/108 s frame -> one chord per beat -> merged segments + the key.
public final class ChordRecognizer: @unchecked Sendable {  // MLModel prediction is thread-safe
    public static let timestep = 108
    public static let bins = 144
    public static let classes = 170
    let model: MLModel
    let mean: Float
    let std: Float

    public init(modelURL: URL, computeUnits: MLComputeUnits = .all) throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = computeUnits
        model = try MLModel(contentsOf: modelURL, configuration: cfg)
        let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        mean = Float(meta["mean"] ?? "") ?? -2.2279879
        std = Float(meta["std"] ?? "") ?? 1.7191329
    }

    /// Where the vocals stem has singing, every `hop` seconds: louder than −24 dB
    /// below the vocals' loud parts (separation leaves a quieter bleed), with gaps
    /// under ½ s (breaths) filled in.
    public static func vocalActivity(_ v: StereoAudio, hop: Double = 0.1) -> [Bool] {
        let size = max(1, Int(hop * AudioIO.sampleRate))
        let frames = v.count / size
        guard frames > 0 else { return [] }
        var rms = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            var acc: Float = 0
            let s0 = f * size
            for i in s0..<(s0 + size) { let x = 0.5 * (v.left[i] + v.right[i]); acc += x * x }
            rms[f] = (acc / Float(size)).squareRoot()
        }
        let loud = rms.sorted()[min(frames - 1, Int(Double(frames) * 0.9))]
        guard loud > 1e-4 else { return [Bool](repeating: false, count: frames) }
        let floor = max(loud * 0.063, 0.003)  // −24 dB, and never below −50 dBFS
        var on = rms.map { $0 > floor }
        let fill = Int((0.5 / hop).rounded())
        var last = -1_000_000
        for f in 0..<frames where on[f] {
            if f - last > 1 && f - last <= fill { for g in (last + 1)..<f { on[g] = true } }
            last = f
        }
        return on
    }

    /// Chords of `audio` (the harmonic stems mixed: no vocals, no drums): one per
    /// half bar (2 beats, from the downbeat) when the beat grid is given.
    public func recognize(_ audio: StereoAudio, beats: [Double]?, downbeat: Int = 0) throws -> SongChords {
        let n = audio.count
        var mono = [Float](repeating: 0, count: n)
        for i in 0..<n { mono[i] = 0.5 * (audio.left[i] + audio.right[i]) }
        let logp = try frameLogProbs(mono, sampleRate: AudioIO.sampleRate)
        let cells = beats.map { Self.halfBars($0, downbeat: downbeat) }
        let raw = Self.segments(logp, beats: cells, duration: Double(n) / AudioIO.sampleRate)
        // A chord shorter than 1½ beats (≈ 0.6 s without beats) is a flicker; one
        // up to a half bar long that shares 3 notes with its neighbour (A / F#m7)
        // is the same harmony heard two ways.
        var beat = 0.4
        if let b = beats, b.count >= 8 {
            let gaps = zip(b.dropFirst(), b).map { $0 - $1 }.sorted()
            beat = max(0.2, min(0.8, gaps[gaps.count / 2]))
        }
        return Self.named(Self.simplify(raw, minDur: 1.5 * beat, shareDur: 2.5 * beat))
    }

    /// log-softmax per frame, frames x 170.
    func frameLogProbs(_ mono: [Float], sampleRate: Double) throws -> [[Float]] {
        let frames = Int(stemdj_chord_feature_frames(Int64(mono.count), sampleRate))
        guard frames > 0 else { return [] }
        var feat = [Float](repeating: 0, count: frames * Self.bins)
        _ = mono.withUnsafeBufferPointer { m in
            feat.withUnsafeMutableBufferPointer { f in
                stemdj_chord_features(m.baseAddress, Int64(mono.count), sampleRate, f.baseAddress, Int32(frames))
            }
        }
        let T = Self.timestep, B = Self.bins, C = Self.classes
        let input = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: B)], dataType: .float32)
        var out: [[Float]] = []
        out.reserveCapacity(frames)
        var start = 0
        while start < frames {
            // One 108-frame window (= one 10 s chunk), zero-padded at the end like BTC.
            let p = input.dataPointer.bindMemory(to: Float.self, capacity: T * B)
            for i in 0..<T {
                let src = start + i
                for b in 0..<B {
                    let v: Float = src < frames ? (feat[src * B + b] - mean) / std : 0
                    p[i * B + b] = v
                }
            }
            let res = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["feature": input]))
            guard let logits = res.featureValue(for: "logits")?.multiArrayValue else { break }
            let s1 = logits.strides[1].intValue, s2 = logits.strides[2].intValue
            let lp = logits.dataPointer.bindMemory(to: Float.self, capacity: logits.count)
            for i in 0..<min(T, frames - start) {
                var row = [Float](repeating: 0, count: C)
                var mx = -Float.greatestFiniteMagnitude
                for c in 0..<C { row[c] = lp[i * s1 + c * s2]; mx = max(mx, row[c]) }
                var sum: Float = 0
                for c in 0..<C { sum += exp(row[c] - mx) }
                let lse = mx + log(sum)
                for c in 0..<C { row[c] -= lse }
                out.append(row)
            }
            start += T
        }
        return out
    }

    // MARK: - pure functions (tested without the model)

    /// Time of feature frame `i`: BTC computes the CQT per 10 s chunk, 108 frames each.
    public static func frameTime(_ i: Int) -> Double {
        Double(i / timestep) * 10.0 + Double(i % timestep) * 2048.0 / 22050.0
    }

    /// Class index -> (root, BTC quality); 168 = X (unknown), 169 = N (no chord).
    public static func label(_ c: Int) -> (root: Int, quality: String) {
        if c >= 168 { return (-1, c == 168 ? "X" : "N") }
        return (c / 14, qualities[c % 14])
    }

    static let qualities = ["min", "maj", "dim", "aug", "min6", "maj6", "min7", "minmaj7", "maj7", "7", "dim7", "hdim7", "sus2", "sus4"]

    /// One class per beat (sum of log-probabilities of its frames; per frame with a
    /// short majority filter when there are no beats), equal neighbours merged,
    /// unknown (X) folded into the chord before it.
    public static func segments(_ logp: [[Float]], beats: [Double]?, duration: Double) -> [(t: Double, d: Double, c: Int)] {
        guard !logp.isEmpty else { return [] }
        var cells: [(t0: Double, t1: Double, c: Int)] = []
        if let beats, beats.count >= 8 {
            var bounds = [0.0] + beats.filter { $0 > 0.05 && $0 < duration - 0.05 } + [duration]
            bounds = bounds.sorted()
            var fi = 0
            for j in 0..<(bounds.count - 1) {
                let a = bounds[j], b = bounds[j + 1]
                if b - a < 1e-3 { continue }
                var acc = [Float](repeating: 0, count: classes)
                var used = 0
                while fi < logp.count && frameTime(fi) < b {
                    if frameTime(fi) >= a {
                        for c in 0..<classes { acc[c] += logp[fi][c] }
                        used += 1
                    }
                    fi += 1
                }
                if used == 0 {  // beat shorter than a frame: take the nearest frame
                    let k = min(logp.count - 1, max(0, Int(((a + b) / 2) / (10.0 / Double(timestep)))))
                    acc = logp[k]
                }
                cells.append((a, b, argmax(acc)))
            }
        } else {
            let raw = logp.map { argmax($0) }
            for i in 0..<raw.count {
                // majority of 5 frames (~0.46 s)
                var votes: [Int: Int] = [:]
                for k in max(0, i - 2)...min(raw.count - 1, i + 2) { votes[raw[k], default: 0] += 1 }
                let c = votes.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!.key
                let t0 = frameTime(i)
                let t1 = i + 1 < raw.count ? frameTime(i + 1) : duration
                cells.append((t0, max(t0, t1), c))
            }
        }
        // X -> previous chord; merge equal neighbours.
        var out: [(t: Double, d: Double, c: Int)] = []
        for cell in cells {
            var c = cell.c
            if c == 168 { c = out.last?.c ?? 169 }
            if let last = out.last, last.c == c {
                out[out.count - 1].d = cell.t1 - last.t
            } else {
                out.append((cell.t0, cell.t1 - cell.t0, c))
            }
        }
        return out
    }

    /// Fewer, steadier chords: a quick change of quality on the same root
    /// (G#m → G#m7 → G#m, B → B7 for a beat) becomes one chord (the quality heard
    /// longest), and any chord shorter than `minDur` joins the chord before it.
    public static func simplify(_ input: [(t: Double, d: Double, c: Int)], minDur: Double,
                                shareDur: Double = 0) -> [(t: Double, d: Double, c: Int)] {
        var s = input
        func root(_ c: Int) -> Int { label(c).root }
        func notes(_ c: Int) -> Set<Int> {
            let (r, q) = label(c)
            guard r >= 0, let iv = tones[q] else { return [] }
            return Set(iv.map { (r + $0) % 12 })
        }
        var changed = true
        while changed {
            changed = false
            // same root, one side short: one chord
            var i = 1
            while i < s.count {
                let a = s[i - 1], b = s[i]
                if root(a.c) >= 0 && root(a.c) == root(b.c) && min(a.d, b.d) < 1.0 {
                    s[i - 1] = (a.t, b.t + b.d - a.t, a.d >= b.d ? a.c : b.c)
                    s.remove(at: i)
                    changed = true
                } else {
                    i += 1
                }
            }
            // nearly the same notes (A / F#m7, C / Am7), the short one up to a half bar: the longer one
            i = 1
            while shareDur > 0 && i < s.count {
                let a = s[i - 1], b = s[i]
                if root(a.c) >= 0 && root(b.c) >= 0 && min(a.d, b.d) <= shareDur
                    && notes(a.c).intersection(notes(b.c)).count >= 3 {
                    s[i - 1] = (a.t, b.t + b.d - a.t, a.d >= b.d ? a.c : b.c)
                    s.remove(at: i)
                    changed = true
                } else {
                    i += 1
                }
            }
            // too short: into the chord before (or after, at the start / after silence)
            if let k = s.indices.first(where: { root(s[$0].c) >= 0 && s[$0].d < minDur }), s.count > 1 {
                if k > 0 && root(s[k - 1].c) >= 0 {
                    s[k - 1].d = s[k].t + s[k].d - s[k - 1].t
                } else if k + 1 < s.count {
                    s[k + 1].d = s[k + 1].t + s[k + 1].d - s[k].t
                    s[k + 1].t = s[k].t
                } else {
                    s[k - 1].d = s[k].t + s[k].d - s[k - 1].t
                }
                s.remove(at: k)
                changed = true
            }
        }
        // merge equal neighbours left over
        var out: [(t: Double, d: Double, c: Int)] = []
        for x in s {
            if let last = out.last, last.c == x.c { out[out.count - 1].d = x.t + x.d - last.t } else { out.append(x) }
        }
        return out
    }

    /// Every other beat from the downbeat: half-bar cells for 4/4.
    public static func halfBars(_ beats: [Double], downbeat: Int) -> [Double] {
        guard beats.count >= 8 else { return beats }
        let start = ((downbeat % 2) + 2) % 2
        return stride(from: start, to: beats.count, by: 2).map { beats[$0] }
    }

    static func argmax(_ v: [Float]) -> Int {
        var best = 0
        for i in 1..<v.count where v[i] > v[best] { best = i }
        return best
    }

    /// Chord tones (semitones from the root) of a BTC quality.
    static let tones: [String: [Int]] = [
        "min": [0, 3, 7], "maj": [0, 4, 7], "dim": [0, 3, 6], "aug": [0, 4, 8],
        "min6": [0, 3, 7, 9], "maj6": [0, 4, 7, 9], "min7": [0, 3, 7, 10], "minmaj7": [0, 3, 7, 11],
        "maj7": [0, 4, 7, 11], "7": [0, 4, 7, 10], "dim7": [0, 3, 6, 9], "hdim7": [0, 3, 6, 10],
        "sus2": [0, 2, 7], "sus4": [0, 5, 7],
    ]

    /// Key from the chord tones weighted by duration (Krumhansl–Kessler profiles).
    public static func key(_ segs: [(t: Double, d: Double, c: Int)]) -> SongKey? {
        var pc = [Double](repeating: 0, count: 12)
        for s in segs {
            let (root, q) = label(s.c)
            guard root >= 0, let iv = tones[q] else { continue }
            for (k, i) in iv.enumerated() { pc[(root + i) % 12] += s.d * (k == 0 ? 1.5 : 1.0) }
        }
        guard pc.reduce(0, +) > 0 else { return nil }
        let major = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        func corr(_ a: [Double], _ b: [Double]) -> Double {
            let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
            var num = 0.0, da = 0.0, db = 0.0
            for i in 0..<12 { num += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
            return num / max(1e-12, (da * db).squareRoot())
        }
        var best = (score: -2.0, tonic: 0, minor: false)
        for tonic in 0..<12 {
            let rotated = (0..<12).map { pc[($0 + tonic) % 12] }
            let a = corr(rotated, major), b = corr(rotated, minor)
            if a > best.score { best = (a, tonic, false) }
            if b > best.score { best = (b, tonic, true) }
        }
        let flats = usesFlats(tonic: best.tonic, minor: best.minor)
        return SongKey(tonic: best.tonic, minor: best.minor, name: noteName(best.tonic, flats: flats) + (best.minor ? "m" : ""))
    }

    /// Keys written with flats (F, Bb, Eb … / Dm, Gm, Cm …).
    static func usesFlats(tonic: Int, minor: Bool) -> Bool {
        let major = minor ? (tonic + 3) % 12 : tonic  // relative major
        return [5, 10, 3, 8, 1].contains(major)  // F Bb Eb Ab Db (F# stays sharp)
    }

    static func noteName(_ pc: Int, flats: Bool) -> String {
        (flats ? ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]
               : ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"])[((pc % 12) + 12) % 12]
    }

    static let suffix: [String: String] = [
        "maj": "", "min": "m", "dim": "dim", "aug": "aug", "min6": "m6", "maj6": "6", "min7": "m7",
        "minmaj7": "mM7", "maj7": "maj7", "7": "7", "dim7": "dim7", "hdim7": "m7b5", "sus2": "sus2", "sus4": "sus4",
    ]

    /// Display name of class `c`, spelled for the key.
    public static func name(_ c: Int, flats: Bool) -> String {
        let (root, q) = label(c)
        guard root >= 0 else { return "" }
        return noteName(root, flats: flats) + (suffix[q] ?? q)
    }

    public static func named(_ segs: [(t: Double, d: Double, c: Int)]) -> SongChords {
        let k = key(segs)
        let flats = k.map { usesFlats(tonic: $0.tonic, minor: $0.minor) } ?? false
        let chords = segs.map { s -> ChordSegment in
            let (root, q) = label(s.c)
            return ChordSegment(t: (s.t * 1000).rounded() / 1000, d: (s.d * 1000).rounded() / 1000,
                                root: root, quality: root >= 0 ? q : "", name: name(s.c, flats: flats))
        }
        return SongChords(key: k, chords: chords)
    }
}

/// One cell of a lyric line shown with chords above it: a sung character (with
/// the chord that starts on it, if any), or a pause in the singing carrying a chord.
public struct SheetCell: Equatable, Sendable {
    public var text: String    // "" for a pause
    public var t: Int          // ms the character starts (pause: the chord's time)
    public var d: Int          // ms
    public var chord: String?
    public var isGap: Bool { text.isEmpty }
    public init(text: String, t: Int, d: Int, chord: String? = nil) {
        self.text = text
        self.t = t
        self.d = d
        self.chord = chord
    }
}

public enum ChordSheet {
    /// A pause in the singing at least this long gets its own chord cells.
    static let pause = 1500

    /// The line's words split into characters (timing spread over each word), each
    /// chord on the character it starts on. One chord per character: a second one
    /// moves to the next free character. Chords in a pause (an interlude) get cells
    /// of their own there, instead of piling onto one character.
    public static func cells(words: [LyricWord], from lineStart: Int, to lineEnd: Int, chords: [ChordSegment]) -> [SheetCell] {
        var chars: [SheetCell] = []
        for (k, w) in words.enumerated() {
            let cs = w.w.map(String.init)
            guard !cs.isEmpty else { continue }
            let step = max(1, w.d / cs.count)
            for (j, c) in cs.enumerated() { chars.append(SheetCell(text: c, t: w.t + j * step, d: step)) }
            let latin = (w.w.unicodeScalars.first?.value ?? 0) < 0x2E80
            if latin && k < words.count - 1 {
                chars.append(SheetCell(text: " ", t: w.t + w.d, d: max(0, words[k + 1].t - w.t - w.d)))
            }
        }
        guard !chars.isEmpty else { return [] }
        var gaps: [Int: [SheetCell]] = [:]  // after character k (-1 = before the first)

        func put(_ name: String, _ ms: Int, from k: Int) {
            // the first free (non-space) character from k on, if it is still near in time
            var j = k
            while j < chars.count && (chars[j].chord != nil || chars[j].text == " ") { j += 1 }
            if j < chars.count && chars[j].t - ms < pause {
                chars[j].chord = name
            } else {
                gaps[k, default: []].append(SheetCell(text: "", t: ms, d: 0, chord: name))
            }
        }

        let inLine = chords.filter { $0.root >= 0 }
            .map { (ms: Int(($0.t * 1000).rounded()), name: $0.name) }
            .filter { $0.ms >= lineStart - 50 && $0.ms < lineEnd - 50 }
        for c in inLine {
            // a chord lands a hair before its syllable: 150 ms of slack
            guard let k = chars.lastIndex(where: { $0.t <= c.ms + 150 }) else {
                if chars[0].t - c.ms > pause / 2 {
                    gaps[-1, default: []].append(SheetCell(text: "", t: c.ms, d: 0, chord: c.name))
                } else {
                    put(c.name, c.ms, from: 0)
                }
                continue
            }
            let end = chars[k].t + chars[k].d
            let next = k + 1 < chars.count ? chars[k + 1].t : lineEnd
            if next - end >= pause && c.ms > end + 300 {
                gaps[k, default: []].append(SheetCell(text: "", t: c.ms, d: 0, chord: c.name))  // in the pause
            } else if chars[k].chord == nil && chars[k].text != " " {
                chars[k].chord = c.name
            } else {
                put(c.name, c.ms, from: k + 1)
            }
        }
        var out = gaps[-1] ?? []
        for (k, c) in chars.enumerated() {
            out.append(c)
            out += gaps[k] ?? []
        }
        return out
    }
}

/// One bar of the chord chart: the chords played in it, in order.
public struct ChordBar: Equatable, Sendable {
    public var t: Double          // bar start, seconds
    public var end: Double
    public var chords: [String]   // names; empty = no chord
    public var vocal: Bool        // sung in (true when unknown)
    public init(t: Double, end: Double, chords: [String], vocal: Bool = true) {
        self.t = t
        self.end = end
        self.chords = chords
        self.vocal = vocal
    }
}

/// A row of the chord chart: up to 4 bars, labelled when it starts an
/// instrumental section (前奏 / 間奏 / 尾奏).
public struct ChordRow: Equatable, Sendable {
    public var bars: [Int]
    public var label: String?
    public var vocal: Bool
}

public enum ChordChart {
    /// Bars from the beat grid (a bar starts on every `beatsPerBar`-th beat from the
    /// downbeat), each with the chords that sound in it for more than a moment.
    /// An intro before the first bar line is a bar of its own; silent bars at the end
    /// are dropped.
    public static func bars(_ chords: [ChordSegment], beats: [Double], downbeat: Int,
                            beatsPerBar: Int = 4, duration: Double,
                            singing: ((Double, Double) -> Double?)? = nil) -> [ChordBar] {
        guard beats.count >= beatsPerBar * 2 else { return [] }
        var starts: [Double] = []
        var i = ((downbeat % beatsPerBar) + beatsPerBar) % beatsPerBar
        while i < beats.count { starts.append(beats[i]); i += beatsPerBar }
        if starts.count >= 2, let last = starts.last {  // past the last beat: same bar length
            let len = last - starts[starts.count - 2]
            var t = last + len
            while len > 0.2 && t < duration - 0.5 * len { starts.append(t); t += len }
        }
        if let first = starts.first, first > 0.5 { starts.insert(0, at: 0) }
        var out: [ChordBar] = []
        for (k, t) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1] : max(t, duration)
            guard end > t else { continue }
            var names: [String] = []
            for c in chords where c.root >= 0 && c.t < end - 0.15 && c.t + c.d > t + 0.15 {
                if names.last != c.name { names.append(c.name) }
            }
            // sung when at least a quarter of the bar has singing
            let sung = singing?(t, end).map { $0 >= 0.25 } ?? true
            out.append(ChordBar(t: t, end: end, chords: names, vocal: sung))
        }
        while let last = out.last, last.chords.isEmpty { out.removeLast() }
        return out
    }

    /// Rows of up to `perRow` bars. Two or more bars in a row without singing are an
    /// instrumental section: 前奏 before the first sung bar, 尾奏 after the last,
    /// 間奏 in between; a section always starts a new row. A single quiet bar inside
    /// a verse (a breath, a pickup) stays with the verse.
    public static func rows(_ bars: [ChordBar], perRow: Int = 4) -> [ChordRow] {
        guard !bars.isEmpty else { return [] }
        // section label per bar (nil = sung part)
        var label = [String?](repeating: nil, count: bars.count)
        let firstSung = bars.firstIndex { $0.vocal }
        let lastSung = bars.lastIndex { $0.vocal }
        var i = 0
        while i < bars.count {
            guard !bars[i].vocal else { i += 1; continue }
            var e = i
            while e + 1 < bars.count && !bars[e + 1].vocal { e += 1 }
            let name: String
            if firstSung == nil { name = "演奏" }
            else if i < firstSung! { name = "前奏" }
            else if e > lastSung! { name = "尾奏" }
            else { name = "間奏" }
            if e - i + 1 >= 2 || firstSung == nil || i < firstSung! || e > lastSung! {
                for x in i...e { label[x] = name }
            }
            i = e + 1
        }
        var out: [ChordRow] = []
        for k in bars.indices {
            let newSection = k == 0 || label[k] != label[k - 1]
            if newSection || out[out.count - 1].bars.count >= perRow {
                out.append(ChordRow(bars: [k], label: newSection ? label[k] : nil, vocal: label[k] == nil))
            } else {
                out[out.count - 1].bars.append(k)
            }
        }
        return out
    }
}
