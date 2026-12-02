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
    /// 3: 標準答案 (0) or 逐句對照 (1); the model shown there when the texts differ.
    @State private var tab = 0
    @State private var shown: LyricsModel?

    /// The song has LRCLIB-based lyrics: every model is timed against that same text.
    private var hasLrcLyrics: Bool { lyrics.map { ($0.source == "aligned" || $0.source == "lrclib") && !$0.lines.isEmpty } ?? false }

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
            Picker("", selection: $tab) {
                Text("3. 標準答案（已標 \(marks.count) 句）").tag(0)
                Text("4. 逐句對照").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            GroupBox { if tab == 0 { truthEditor } else { lineByLine } }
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
            Text("每個模型都重新聽一次人聲，結果分開存，不會動到這首現在的歌詞；第一次用的模型會先下載（秒數只算聽寫，不含下載和準備）。")
                .font(.caption).foregroundStyle(.secondary)
            if !hasLrcLyrics {
                Text("這首目前沒有 LRCLIB 的歌詞，每個模型只能各自聽寫，沒有共同的正確歌詞可以比。先按歌曲頁的「搜尋歌詞」選對的歌詞，再來比較。")
                    .font(.caption).foregroundStyle(.orange)
            }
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
                                HStack(spacing: 6) {
                                    Button("看歌詞") { shown = m; tab = 1 }
                                        .help("在「逐句對照」看這個模型的結果")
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

    // MARK: - 4. line by line

    /// Results timed against the reference lyrics (same lines): their line starts side by side.
    private var alignedModels: [LyricsModel] {
        guard let ref = reference else { return [] }
        return LyricsModel.allCases.filter { m in
            guard let l = results[m]?.lyrics, l.source != "whisper", l.lines.count == ref.lines.count else { return false }
            return zip(l.lines, ref.lines).allSatisfy { norm($0.text) == norm($1.text) }
        }
    }

    private func clock(_ ms: Int) -> String {
        String(format: "%ld:%04.1f", max(0, ms) / 60_000, Double(max(0, ms) % 60_000) / 1000)
    }

    private var lineByLine: some View {
        let cols = alignedModels
        return VStack(alignment: .leading, spacing: 6) {
            if let ref = reference, !cols.isEmpty {
                Text("同一份歌詞，各模型對出的每句開始時間；有標答案的句子：綠＝0.3 秒內、橘＝1 秒內、紅＝差超過 1 秒。點一行跳到那裡聽。")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView([.vertical, .horizontal]) {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                        GridRow {
                            Text("歌詞"); Text("答案")
                            ForEach(cols) { m in Text(m.label) }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        ForEach(0..<ref.lines.count, id: \.self) { i in
                            let truth = marks.first { $0.i == i }?.ms
                            GridRow {
                                Text(ref.lines[i].text.isEmpty ? "♪" : ref.lines[i].text)
                                    .lineLimit(1).frame(maxWidth: 320, alignment: .leading)
                                Text(truth.map(clock) ?? "").foregroundStyle(.orange).monospacedDigit()
                                ForEach(cols) { m in
                                    let t = results[m]?.lyrics.lines[i].t ?? 0
                                    Text(clock(t)).monospacedDigit().foregroundStyle(color(t, truth))
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { player.seek(to: max(0, Double(truth ?? ref.lines[i].t) / 1000 - 2)) }
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 260)
            } else {
                // No shared lyrics: what each model heard, one at a time.
                let done = LyricsModel.allCases.filter { results[$0] != nil }
                if done.isEmpty {
                    Text("還沒有結果。").foregroundStyle(.secondary)
                } else {
                    Picker("模型", selection: Binding(get: { shown ?? done[0] }, set: { shown = $0 })) {
                        ForEach(done) { m in Text(m.label).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    Text("各模型自己聽寫的結果（沒有共同的正確歌詞時，只能這樣看誰聽得比較像）。點一行跳到那裡聽。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let l = results[shown ?? done[0]]?.lyrics {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(0..<l.lines.count, id: \.self) { i in
                                    HStack(spacing: 10) {
                                        Text(clock(l.lines[i].t)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            .frame(width: 52, alignment: .trailing)
                                        Text(l.lines[i].text)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture { player.seek(to: max(0, Double(l.lines[i].t) / 1000 - 2)) }
                                }
                            }
                            .padding(8)
                        }
                        .frame(minHeight: 260)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(_ t: Int, _ truth: Int?) -> Color {
        guard let truth else { return .primary }
        let d = abs(t - truth)
        return d <= 300 ? .green : (d <= 1000 ? .orange : .red)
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
