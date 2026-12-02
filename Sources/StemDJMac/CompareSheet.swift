import StemCore
import SwiftUI

/// 模型比較: run several recognizers on one song (each result kept apart), mark a few
/// line starts by ear as the reference, and see per model how fast it was, how much
/// of the lyrics it heard, and how far its line starts are from the marks.
struct CompareSheet: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @Binding var lyrics: SongLyricsOut?

    @State private var chosen: Set<LyricsModel> = Set(LyricsModel.allCases)
    @State private var results: [LyricsModel: Library.CompareResult] = [:]
    @State private var marks: [Library.TruthMark] = []
    /// The line ⏎ marks next.
    @State private var next = 0

    /// The lines marked against: the song's lyrics, else a compared result.
    private var reference: SongLyricsOut? {
        if let l = lyrics, !l.lines.isEmpty { return l }
        return LyricsModel.allCases.compactMap { results[$0]?.lyrics }.first { !$0.lines.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("模型比較：\(song.title)").font(.headline).lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            GroupBox("1. 要比的模型") { modelPicker }
            GroupBox("2. 結果") { resultTable }
            GroupBox("3. 標準答案（已標 \(marks.count) 句）") { truthEditor }
        }
        .padding(16)
        .frame(minWidth: 760, idealWidth: 860, minHeight: 780, idealHeight: 920)
        .onAppear(perform: reload)
        .onChange(of: library.compareStatus[song.id]) { _, _ in reload() }
    }

    // MARK: - 1. models

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(LyricsModel.allCases) { m in
                Toggle(isOn: Binding(get: { chosen.contains(m) },
                                     set: { on in if on { chosen.insert(m) } else { chosen.remove(m) } })) {
                    HStack(spacing: 8) {
                        Text(m.label)
                        Text(m.note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
            HStack(spacing: 8) {
                if let st = library.compareStatus[song.id] {
                    ProgressView().controlSize(.small)
                    Text(st).font(.caption).lineLimit(1)
                    Button("停止") { library.stopCompare() }
                } else {
                    Button("開始比較") { library.compareModels(song, LyricsModel.allCases.filter { chosen.contains($0) }) }
                        .disabled(chosen.isEmpty || song.status != .done)
                }
                Spacer()
            }
            .padding(.top, 4)
            Text("每個模型都重新聽一次人聲，結果分開存，不會動到這首現在的歌詞；第一次用的模型會先下載。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 2. results

    private struct Score { var mean: Double; var within03: Double; var within1: Double; var n: Int }

    private var resultTable: some View {
        let done = LyricsModel.allCases.filter { results[$0] != nil }
        return VStack(alignment: .leading, spacing: 6) {
            if done.isEmpty {
                Text("還沒有結果。").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("模型"); Text("聽寫"); Text("歌詞對上"); Text("和答案平均差"); Text("0.3 秒內"); Text("1 秒內"); Text("")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ForEach(done) { m in
                        if let r = results[m] {
                            let sc = score(r.lyrics)
                            GridRow {
                                Text(m.label)
                                Text("\(Int(r.seconds.rounded())) 秒").monospacedDigit()
                                Text(heardText(r.lyrics)).monospacedDigit()
                                Text(sc.map { String(format: "%.2f 秒（%ld 句）", $0.mean, $0.n) } ?? "—").monospacedDigit()
                                Text(sc.map { "\(Int(($0.within03 * 100).rounded()))%" } ?? "—").monospacedDigit()
                                Text(sc.map { "\(Int(($0.within1 * 100).rounded()))%" } ?? "—").monospacedDigit()
                                Button("用這個") {
                                    library.useCompareResult(song, r)
                                    lyrics = r.lyrics
                                }
                                .help("把這個模型的結果設成這首的歌詞")
                            }
                        }
                    }
                }
            }
            Text("「歌詞對上」：LRCLIB 的歌詞有多少被模型聽到（越高＝聽得越準）。「和答案」：跟你在下面標的句子開頭比，差越少越準。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heardText(_ l: SongLyricsOut) -> String {
        switch l.source {
        case "aligned": return "\(Int((l.matched * 100).rounded()))%"
        case "lrclib": return "沒對上（用 LRCLIB 時間）"
        default: return "沒歌詞（純聽寫）"
        }
    }

    private func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// The result's line for a mark: same index and text, else the nearest line with that text.
    private func lineIndex(in l: SongLyricsOut, for m: Library.TruthMark) -> Int? {
        let t = norm(m.text)
        if l.lines.indices.contains(m.i), norm(l.lines[m.i].text) == t { return m.i }
        return l.lines.indices.filter { norm(l.lines[$0].text) == t }.min { abs($0 - m.i) < abs($1 - m.i) }
    }

    private func score(_ l: SongLyricsOut) -> Score? {
        var errs: [Double] = []
        for m in marks {
            guard let i = lineIndex(in: l, for: m) else { continue }
            errs.append(abs(Double(l.lines[i].t - m.ms)) / 1000)
        }
        guard !errs.isEmpty else { return nil }
        let n = Double(errs.count)
        return Score(mean: errs.reduce(0, +) / n,
                     within03: Double(errs.filter { $0 <= 0.3 }.count) / n,
                     within1: Double(errs.filter { $0 <= 1.0 }.count) / n,
                     n: errs.count)
    }

    // MARK: - 3. reference marks

    private var truthEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(player.isPlaying ? "暫停" : "播放") { player.togglePlay() }
                Text(String(format: "%ld:%04.1f", Int(player.position) / 60, player.position.truncatingRemainder(dividingBy: 60)))
                    .monospacedDigit()
                Button("這句開始了 ⏎") { markNext() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(reference == nil)
                if !marks.isEmpty {
                    Button("清除答案") {
                        marks = []
                        library.saveTruth(song, [])
                    }
                }
                Spacer()
            }
            Text("播放時，聽到藍色那句開始唱就按 ⏎，會自動換到下一句。點一行從那行開始標（播放跳到它前 3 秒）；右鍵可拿掉。標 5～10 句就夠，分散在主歌、副歌、間奏後最好。按鍵會比真正開口晚一點點，但每個模型都跟同一份答案比，比較時一樣公平。")
                .font(.caption).foregroundStyle(.secondary)
            if let ref = reference {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(0..<ref.lines.count, id: \.self) { i in
                                let mark = marks.first { $0.i == i }
                                HStack(spacing: 10) {
                                    Text(mark.map { String(format: "%ld:%04.1f", $0.ms / 60_000, Double($0.ms % 60_000) / 1000) } ?? "")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.orange)
                                        .frame(width: 52, alignment: .trailing)
                                    Text(ref.lines[i].text.isEmpty ? "♪" : ref.lines[i].text)
                                        .foregroundStyle(i == next ? Color.accentColor : (mark != nil ? Color.primary : Color.secondary))
                                        .fontWeight(i == next ? .bold : .regular)
                                    Spacer(minLength: 0)
                                }
                                .id(i)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    next = i
                                    player.seek(to: max(0, Double(ref.lines[i].t) / 1000 - 3))
                                }
                                .contextMenu {
                                    if mark != nil {
                                        Button("拿掉這句答案") {
                                            marks.removeAll { $0.i == i }
                                            library.saveTruth(song, marks)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(minHeight: 240)
                    .onChange(of: next) { _, n in withAnimation { proxy.scrollTo(n, anchor: .center) } }
                }
            } else {
                Text("這首還沒有歌詞；先跑一次比較，就能用結果的歌詞來標。").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func markNext() {
        guard let ref = reference, ref.lines.indices.contains(next) else { return }
        let ms = Int(player.position * 1000)
        marks.removeAll { $0.i == next }
        marks.append(Library.TruthMark(i: next, text: ref.lines[next].text, ms: ms))
        library.saveTruth(song, marks)
        var n = next + 1
        while ref.lines.indices.contains(n), ref.lines[n].text.trimmingCharacters(in: .whitespaces).isEmpty { n += 1 }
        next = n
    }

    private func reload() {
        results = library.compareResults(song)
        marks = library.truth(song)
        if next == 0, let last = marks.map(\.i).max() { next = last + 1 }
    }
}
