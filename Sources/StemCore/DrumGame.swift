import Foundation

/// Stable lane IDs shared by the Mac keyboard and future touch clients.
public enum DrumLane: Int, Codable, CaseIterable {
    case kick, snare, closedHat, openHat, highTom, lowTom, crash, ride

    public var label: String {
        ["底鼓", "小鼓", "閉 Hi-hat", "開 Hi-hat", "高 Tom", "低 Tom", "Crash", "Ride"][rawValue]
    }
    public var key: String { ["A", "S", "D", "F", "J", "K", "L", ";"][rawValue] }
}

public struct DrumNote: Codable, Equatable {
    public var time: Double
    public var lane: DrumLane
    public var velocity: Double
    public var inferred: Bool
    public init(time: Double, lane: DrumLane, velocity: Double = 1, inferred: Bool = false) {
        self.time = time; self.lane = lane; self.velocity = velocity; self.inferred = inferred
    }
}

/// A portable chart. Practice patterns follow the detected beat grid; they are
/// explicitly NOT a transcription of individual drums in the source recording.
public struct DrumChart: Codable {
    public let version: Int
    public let duration: Double
    public let notes: [DrumNote]
    public let source: String

    public init(duration: Double, notes: [DrumNote], source: String = "beat-grid-practice") {
        version = 1
        let validDuration = duration.isFinite ? max(0, duration) : 0
        self.duration = validDuration
        self.notes = notes.filter { $0.time.isFinite && $0.time >= 0 && $0.time < validDuration }
            .sorted { $0.time == $1.time ? $0.lane.rawValue < $1.lane.rawValue : $0.time < $1.time }
        self.source = source
    }

    /// A deterministic, original drum exercise using measured beat times.
    /// No guessed drum classifications are presented as recognised instruments.
    public static func practice(beats: [Double], duration: Double, dense: Bool) -> DrumChart {
        let grid = Array(Set(beats.filter { $0.isFinite && $0 >= 0 && $0 < duration })).sorted()
        var notes: [DrumNote] = []
        for (i, t) in grid.enumerated() {
            let step = i % 16
            let lane: DrumLane
            switch step {
            case 0: lane = .crash
            case 2, 6, 10: lane = .snare
            case 12: lane = .ride
            case 13: lane = .highTom
            case 14: lane = .lowTom
            case 15: lane = .openHat
            case 5, 9: lane = .closedHat
            default: lane = .kick
            }
            notes.append(DrumNote(time: t, lane: lane))
            if dense, i + 1 < grid.count {
                let gap = grid[i + 1] - t
                // Never create notes at virtually simultaneous/noisy beat markers.
                if gap >= 0.24 && gap <= 1.5 {
                    notes.append(DrumNote(time: t + gap / 2, lane: .closedHat))
                }
            }
        }
        return DrumChart(duration: duration, notes: notes)
    }
}

public enum DrumAnalysisEngine: String, Codable, CaseIterable, Identifiable {
    case mdx23c, larsnet
    public var id: String { rawValue }
    public var label: String { self == .mdx23c ? "MDX23C DrumSep" : "LarsNet" }
    public var licenseNote: String {
        self == .mdx23c ? "權重授權待確認，勿視為可商用" : "權重：CC BY-NC 4.0（非商業）"
    }
}

public struct DrumStemResult: Codable {
    public let name: String
    public let file: String
    public let noteCount: Int
}

public struct DrumAnalysisResult: Codable {
    public let version: Int
    public let engine: DrumAnalysisEngine
    public let revision: String
    public let sourceSHA256: String
    public let device: String
    public let seconds: Double
    public let onsetSeconds: Double?
    public let reusedStems: Bool?
    public let duration: Double
    public let notes: [DrumNote]
    public let stems: [DrumStemResult]
    public let warnings: [String]
    public var chart: DrumChart { DrumChart(duration: duration, notes: notes, source: engine.rawValue) }
}

/// Compare the five families both models actually output. Temporal agreement is
/// not an accuracy score: neither model is a ground-truth reference.
public struct DrumComparison {
    public let matched: Int
    public let totalA: Int
    public let totalB: Int
    public var agreement: Double { totalA + totalB == 0 ? 0 : Double(2 * matched) / Double(totalA + totalB) }

    public init(_ a: [DrumNote], _ b: [DrumNote], tolerance: Double = 0.05) {
        func family(_ lane: DrumLane) -> Int {
            switch lane {
            case .kick: return 0
            case .snare: return 1
            case .closedHat, .openHat: return 2
            case .highTom, .lowTom: return 3
            case .crash, .ride: return 4
            }
        }
        var matches = 0
        let aa = a.filter { $0.time.isFinite }, bb = b.filter { $0.time.isFinite }
        for f in 0..<5 {
            let x = aa.filter { family($0.lane) == f }.map(\.time).sorted()
            let y = bb.filter { family($0.lane) == f }.map(\.time).sorted()
            var i = 0, j = 0
            while i < x.count && j < y.count {
                if abs(x[i] - y[j]) <= max(0, tolerance) { matches += 1; i += 1; j += 1 }
                else if x[i] < y[j] { i += 1 } else { j += 1 }
            }
        }
        matched = matches; totalA = aa.count; totalB = bb.count
    }
}

public enum DrumJudgement: String, Codable, CaseIterable {
    case perfect = "Perfect", good = "Good", ok = "OK", miss = "Miss"
    public var points: Int {
        switch self { case .perfect: return 1000; case .good: return 600; case .ok: return 250; case .miss: return 0 }
    }
}

/// One clock conversion for rendering, expiry and input. Positive calibration
/// delays the visual judgement line crossing to match later audible playback.
public enum DrumTiming {
    public static func chartTime(audioTime: Double, offsetMS: Double) -> Double {
        audioTime - (offsetMS.isFinite ? offsetMS / 1000 : 0)
    }

    public static func inputTime(audioTime: Double, offsetMS: Double,
                                 eventUptime: Double?, observedUptime: Double) -> Double {
        var delay = 0.0
        if let eventUptime, eventUptime.isFinite, observedUptime.isFinite,
           eventUptime >= 0, eventUptime <= observedUptime {
            delay = observedUptime - eventUptime
        }
        return chartTime(audioTime: audioTime - delay, offsetMS: offsetMS)
    }
}

public struct DrumHit {
    public let index: Int
    public let judgement: DrumJudgement
    /// Negative = early, positive = late, in seconds of the chart timeline.
    public let error: Double
}

/// Uses the caller's audio time, never frame counts or a UI timer. Keyboard and
/// touch inputs call the same hit(lane:at:) entry point.
public struct DrumGameSession {
    public static let hitWindow = 0.140
    public let chart: DrumChart
    public private(set) var results: [DrumJudgement?]
    public private(set) var score = 0
    public private(set) var combo = 0
    public private(set) var maxCombo = 0
    public private(set) var strayHits = 0
    public private(set) var judgedCount = 0
    public private(set) var lastHit: DrumHit?
    public private(set) var recentMisses: [Int] = []
    private var expiryCursor = 0
    private var laneIndices: [[Int]]
    private var laneCursors = Array(repeating: 0, count: 8)

    public init(chart: DrumChart) {
        self.chart = chart
        results = Array(repeating: nil, count: chart.notes.count)
        laneIndices = Array(repeating: [], count: 8)
        for (i, note) in chart.notes.enumerated() { laneIndices[note.lane.rawValue].append(i) }
    }

    public var accuracy: Double {
        let total = judgedCount + strayHits
        return total == 0 ? 0 : Double(score) / Double(total * 1000)
    }

    public func count(_ judgement: DrumJudgement) -> Int { results.filter { $0 == judgement }.count }

    @discardableResult
    public mutating func advance(to time: Double) -> Int {
        recentMisses = []
        guard time.isFinite else { return 0 }
        var misses = 0
        while expiryCursor < chart.notes.count && chart.notes[expiryCursor].time < time - Self.hitWindow {
            if results[expiryCursor] == nil {
                resolve(expiryCursor, .miss); misses += 1; recentMisses.append(expiryCursor)
            }
            expiryCursor += 1
        }
        return misses
    }

    @discardableResult
    public mutating func hit(lane: DrumLane, at time: Double) -> DrumJudgement? {
        lastHit = nil
        guard time.isFinite else { return nil }
        advance(to: time)
        let laneID = lane.rawValue
        let indices = laneIndices[laneID]
        while laneCursors[laneID] < indices.count && results[indices[laneCursors[laneID]]] != nil {
            laneCursors[laneID] += 1
        }
        var candidate: Int?
        let epsilon = 1e-9
        var distance = Self.hitWindow + epsilon
        for p in laneCursors[laneID]..<indices.count {
            let index = indices[p]
            let delta = chart.notes[index].time - time
            if delta > Self.hitWindow + epsilon { break }
            if results[index] == nil && abs(delta) <= Self.hitWindow + epsilon && abs(delta) < distance {
                candidate = index
                distance = abs(delta)
            }
        }
        guard let index = candidate else { strayHits += 1; combo = 0; return nil }
        let judgement: DrumJudgement = distance <= 0.045 + epsilon ? .perfect : distance <= 0.090 + epsilon ? .good : .ok
        lastHit = DrumHit(index: index, judgement: judgement, error: time - chart.notes[index].time)
        resolve(index, judgement)
        return judgement
    }

    public mutating func finish() {
        for i in results.indices where results[i] == nil { resolve(i, .miss) }
        expiryCursor = chart.notes.count
    }

    private mutating func resolve(_ index: Int, _ judgement: DrumJudgement) {
        results[index] = judgement
        judgedCount += 1
        score += judgement.points
        if judgement == .miss { combo = 0 } else { combo += 1; maxCombo = max(maxCombo, combo) }
    }
}
