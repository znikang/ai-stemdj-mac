import Foundation

public enum DrumDifficulty: String, CaseIterable, Identifiable {
    case easy, medium, hard
    public var id: String { rawValue }
    public var label: String {
        switch self { case .easy: return "簡單"; case .medium: return "中等"; case .hard: return "困難" }
    }
    public var lanes: [DrumLane] {
        switch self {
        case .easy: return [.kick, .snare]
        case .medium: return [.kick, .snare, .closedHat, .openHat]
        case .hard: return DrumLane.allCases
        }
    }
    public var detail: String {
        switch self {
        case .easy: return "2 鍵 · 大鼓、小鼓 · 減少連打"
        case .medium: return "4 鍵 · 加入開／閉 Hi-hat"
        case .hard: return "8 鍵 · 完整鼓譜"
        }
    }

    /// Only remove existing notes; never quantize, shift, invent, or relabel.
    /// Medium keeps every easy note as an anchor, so the levels are nested.
    public func chart(from original: DrumChart) -> DrumChart {
        if self == .hard { return original }
        let easy = thin(original.notes, lanes: DrumDifficulty.easy.lanes, gap: 0.28, anchors: [])
        let notes = self == .easy ? easy : thin(original.notes, lanes: lanes, gap: 0.14, anchors: easy)
        return DrumChart(duration: original.duration, notes: notes, source: original.source + "/difficulty-" + rawValue)
    }

    private func thin(_ notes: [DrumNote], lanes: [DrumLane], gap: Double, anchors: [DrumNote]) -> [DrumNote] {
        var result = anchors
        var times = Array(repeating: [Double](), count: DrumLane.allCases.count)
        for note in anchors { times[note.lane.rawValue].append(note.time) }
        for note in notes where lanes.contains(note.lane) {
            let lane = note.lane.rawValue
            var lo = 0, hi = times[lane].count
            while lo < hi {
                let mid = (lo + hi) / 2
                if times[lane][mid] < note.time { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 && note.time - times[lane][lo - 1] < gap - 1e-9 { continue }
            if lo < times[lane].count && times[lane][lo] - note.time < gap - 1e-9 { continue }
            times[lane].insert(note.time, at: lo)
            result.append(note)
        }
        return result.sorted { $0.time == $1.time ? $0.lane.rawValue < $1.lane.rawValue : $0.time < $1.time }
    }
}
