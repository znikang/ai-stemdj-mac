import StemCore
import SwiftUI

/// 模型比較: each recognizer transcribes the song on its own (no lyrics looked up, no
/// language hint); then, against the song's correct lyrics and a few line starts marked
/// by ear, see per model how fast it was, how many characters it got wrong, how much of
/// the lyrics it heard, and how close its timing is.
struct CompareSheet: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @Binding var lyrics: SongLyricsOut?

    @State private var chosen: Set<LyricsModel> = Set(LyricsModel.allCases)   // Cohere ones too (測試中)
    @State private var results: [LyricsModel: Library.CompareResult] = [:]
    @State private var evals: [LyricsModel: Eval] = [:]
    @State private var marks: [Library.TruthMark] = []
    /// The line ⏎ marks next.
    @State private var next = 0
    /// 標準答案 (0) / 逐句對照 (1) / 聽寫原文 (2); the model shown in 聽寫原文.
    @State private var tab = 0
    @State private var shown: LyricsModel?
    /// 用歌詞網站的時間當答案: looking it up / what came of it.
    @State private var siteBusy = false
    @State private var siteNote: String?
    @State private var confirmSite = false

    /// One model's result against the reference lyrics (worked out once per change).
    struct Eval {
        var errorRate: Double?          // characters wrong / reference characters
        var heardShare: Double?         // share of the lyrics found in what it heard
        var lines: [LyricLineOut]       // the reference lines timed by this model (empty: no reference)
    }

    /// The correct lyrics: the song's LRCLIB-based lyrics (found or picked with 搜尋歌詞).
    private var reference: SongLyricsOut? {
        guard let l = lyrics, l.source == "aligned" || l.source == "lrclib", !l.lines.isEmpty else { return nil }
        return l
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("模型比較：\(song.title)").font(.headline).lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            GroupBox("1. 各模型獨立聽寫") { modelPicker }
            GroupBox("2. 結果（跟正確歌詞和標準答案比）") { resultTable }
            Picker("", selection: $tab) {
                Text(marks.contains(where: { $0.site == true }) ? "標準答案（歌詞網站 \(marks.count) 句）" : "標準答案（已標 \(marks.count) 句）").tag(0)
                Text("逐句對照").tag(1)
                Text("聽寫原文").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            GroupBox {
                switch tab {
                case 0: truthEditor
                case 1: lineByLine
                default: transcripts
                }
            }
        }
        .padding(16)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 800, idealHeight: 940)
        .onAppear(perform: reload)
        .onChange(of: library.compareStatus[song.id]) { _, _ in reload() }
        .onChange(of: lyrics?.lines.count) { _, _ in evaluate() }
        .onChange(of: player.isPlaying) { _, playing in
            // Start marking where the song is, not at the first line.
            guard playing, let ref = reference else { return }
            let ms = Int(player.position * 1000)
            if !ref.lines.indices.contains(next) || abs(ref.lines[next].t - ms) > 15_000,
               let i = lineAt(ms, ref) { next = i }
        }
        .onChange(of: lyrics?.trackName) { _, _ in evaluate() }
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
            Text("每個模型只聽人聲、自己寫出聽到的字和時間（不抓歌詞、不給語言提示），結果分開存，不動這首的歌詞。秒數只算聽寫，不含第一次下載和準備。")
                .font(.caption).foregroundStyle(.secondary)
            if reference == nil {
                Text("要評準確度需要正確歌詞：這首目前沒有 LRCLIB 的歌詞，先按歌曲頁的「搜尋歌詞」選對的（不必重跑模型，選好結果就會算出來）。")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 2. results

    private struct Score { var mean: Double; var within03: Double; var within1: Double; var n: Int }

    private func pct(_ x: Double?) -> String { x.map { "\(Int(($0 * 100).rounded()))%" } ?? "—" }

    private var resultTable: some View {
        let done = LyricsModel.allCases.filter { results[$0] != nil }
        return VStack(alignment: .leading, spacing: 6) {
            if done.isEmpty {
                Text("還沒有結果。").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("模型"); Text("聽寫"); Text("字錯率"); Text("聽到歌詞"); Text("和答案平均差"); Text("0.3 秒內"); Text("1 秒內"); Text("")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    ForEach(done) { m in
                        if let r = results[m] {
                            let e = evals[m]
                            let sc = e.flatMap { score($0.lines) }
                            GridRow {
                                Text(m.label)
                                Text("\(Int(r.seconds.rounded())) 秒").monospacedDigit()
                                Text(pct(e?.errorRate)).monospacedDigit()
                                Text(pct(e?.heardShare)).monospacedDigit()
                                Text(sc.map { String(format: "%.2f 秒（%ld 句）", $0.mean, $0.n) } ?? "—").monospacedDigit()
                                Text(pct(sc?.within03)).monospacedDigit()
                                Text(pct(sc?.within1)).monospacedDigit()
                                HStack(spacing: 6) {
                                    Button("原文") { shown = m; tab = 2 }.help("看這個模型聽寫出來的字")
                                    Button("用這個") { lyrics = library.useCompareResult(song, r, reference: reference) }
                                        .help(reference == nil ? "把這個模型的聽寫設成這首的歌詞"
                                                               : "用這個模型的時間對正確歌詞，設成這首的歌詞")
                                }
                            }
                        }
                    }
                }
            }
            Text("字錯率：聽寫和正確歌詞差幾成（越低越好；繁簡、片假名平假名不算錯，日文漢字和假名寫法不同會算錯）。聽到歌詞：正確歌詞有幾成出現在聽寫裡。和答案：用該模型的時間排正確歌詞，每句開頭跟你標的差多少" +
                 (keyLag > 0 ? String(format: "（已扣掉按 ⏎ 的反應時間 %.2f 秒）。", keyLag) : "。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// How much later than the singing ⏎ gets pressed (reaction time), the same for every
    /// model: the median of (mark − model time) over all models' close lines, 0…0.4 s.
    /// Taken off before scoring, so 0.3 秒內 means the model, not the finger.
    private var keyLag: Double {
        if marks.contains(where: { $0.site == true }) { return 0 }  // no finger involved
        var d: [Double] = []
        for e in evals.values where !e.lines.isEmpty {
            for m in marks where e.lines.indices.contains(m.i) {
                let x = Double(m.ms - e.lines[m.i].t) / 1000
                if abs(x) < 1.5 { d.append(x) }
            }
        }
        guard d.count >= 4 else { return 0 }
        d.sort()
        return min(0.4, max(0, d[d.count / 2]))
    }

    private func score(_ lines: [LyricLineOut]) -> Score? {
        guard !lines.isEmpty else { return nil }
        let lag = keyLag
        var errs: [Double] = []
        for m in marks where lines.indices.contains(m.i) {
            errs.append(abs(Double(m.ms - lines[m.i].t) / 1000 - lag))
        }
        guard !errs.isEmpty else { return nil }
        let n = Double(errs.count)
        return Score(mean: errs.reduce(0, +) / n,
                     within03: Double(errs.filter { $0 <= 0.3 }.count) / n,
                     within1: Double(errs.filter { $0 <= 1.0 }.count) / n,
                     n: errs.count)
    }

    // MARK: - 逐句對照

    private func clock(_ ms: Int) -> String {
        String(format: "%ld:%04.1f", max(0, ms) / 60_000, Double(max(0, ms) % 60_000) / 1000)
    }

    private func color(_ t: Int, _ truth: Int?) -> Color {
        guard let truth else { return .primary }
        let d = abs(truth - Int(keyLag * 1000) - t)
        return d <= 300 ? .green : (d <= 1000 ? .orange : .red)
    }

    private var lineByLine: some View {
        let cols = LyricsModel.allCases.filter { !(evals[$0]?.lines.isEmpty ?? true) }
        return VStack(alignment: .leading, spacing: 6) {
            if let ref = reference, !cols.isEmpty {
                Text("正確歌詞的每一句，用各模型聽到的時間排出來的開始時間；有標答案的句子：綠＝0.3 秒內、橘＝1 秒內、紅＝差超過 1 秒。點一行跳到那裡聽。")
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
                                Text(truth.map { clock($0) } ?? "").foregroundStyle(.orange).monospacedDigit()
                                ForEach(cols) { m in
                                    let ls = evals[m]?.lines ?? []
                                    let t = ls.indices.contains(i) ? ls[i].t : 0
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
                Text(reference == nil ? "需要正確歌詞（「搜尋歌詞」選對的）才能逐句對照；先到「聽寫原文」看各模型聽到什麼。"
                                      : "還沒有結果。")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 聽寫原文

    private var transcripts: some View {
        let done = LyricsModel.allCases.filter { results[$0] != nil }
        return VStack(alignment: .leading, spacing: 6) {
            if done.isEmpty {
                Text("還沒有結果。").foregroundStyle(.secondary)
            } else {
                Picker("模型", selection: Binding(get: { shown ?? done[0] }, set: { shown = $0 })) {
                    ForEach(done) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                Text("這個模型自己聽寫出來的字和時間（沒看過歌詞）。點一行跳到那裡聽。")
                    .font(.caption).foregroundStyle(.secondary)
                if let r = results[shown ?? done[0]] {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(0..<r.heard.count, id: \.self) { i in
                                let start = r.heard[i].words.first?.start ?? 0
                                HStack(spacing: 10) {
                                    Text(clock(Int(start * 1000))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        .frame(width: 52, alignment: .trailing)
                                    Text(r.heard[i].text)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { player.seek(to: max(0, start - 2)) }
                            }
                        }
                        .padding(8)
                    }
                    .frame(minHeight: 260)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 標準答案

    private var truthEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(player.isPlaying ? "暫停" : "播放") { player.togglePlay() }
                Text(clock(Int(player.position * 1000))).monospacedDigit()
                Button("這句開始了 ⏎") { markNext() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(reference == nil || !player.isPlaying)
                    .help(player.isPlaying ? "" : "先按播放，邊聽邊標")
                if !marks.isEmpty {
                    Button("清除答案") {
                        marks = []
                        siteNote = nil
                        library.saveTruth(song, [])
                    }
                }
                Spacer()
                Button(siteBusy ? "查詢中…" : "用歌詞網站的時間當答案") {
                    if marks.contains(where: { $0.site != true }) { confirmSite = true } else { useSiteTimes() }
                }
                .disabled(reference == nil || siteBusy)
                .help("拿 LRCLIB 的每句時間當標準答案，不用手動標。只有歌詞網站的版本跟這個錄音一樣（同一個錄音室版）才準。")
                .confirmationDialog("用歌詞網站的時間取代你標的 \(marks.count) 句答案？", isPresented: $confirmSite) {
                    Button("取代") { useSiteTimes() }
                    Button("取消", role: .cancel) {}
                }
            }
            if let n = siteNote {
                Text(n).font(.callout).foregroundStyle(.secondary)
            } else if marks.contains(where: { $0.site == true }) {
                Text("目前的答案是歌詞網站的時間（只有同一個錄音版本才準，分數當參考）。").font(.callout).foregroundStyle(.secondary)
            }
            if let w = markWarning {
                Text(w).font(.callout).foregroundStyle(.orange)
            }
            Text("播放時，聽到藍色那句開始唱就按 ⏎，會自動換到下一句（從中間開始播，藍色會跳到正在唱的附近）。點一行從那行開始標（播放跳到它前 3 秒）；右鍵可拿掉。標 5～10 句就夠，分散在主歌、副歌、間奏後最好。按鍵會比開口晚一點點，但每個模型都跟同一份答案比，一樣公平。")
                .font(.caption).foregroundStyle(.secondary)
            if let ref = reference {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(0..<ref.lines.count, id: \.self) { i in
                                let mark = marks.first { $0.i == i }
                                HStack(spacing: 10) {
                                    Text(mark.map { clock($0.ms) } ?? "")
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
                Text("先用「搜尋歌詞」選對這首的正確歌詞，才能標答案。").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Marks that can't be right: earlier than a line before them, or far from where the
    /// lyrics site puts the line (e.g. ⏎ pressed while paused, or for the wrong line).
    private var markWarning: String? {
        guard let ref = reference, !marks.isEmpty, !marks.contains(where: { $0.site == true }) else { return nil }
        let sorted = marks.sorted { $0.i < $1.i }
        var bad = 0, last = Int.min
        for m in sorted {
            let far = ref.lines.indices.contains(m.i) && abs(ref.lines[m.i].t - m.ms) > 60_000
            if m.ms <= last || far { bad += 1 }
            last = max(last, m.ms)
        }
        guard bad > 0 else { return nil }
        return "有 \(bad) 句標的時間怪怪的（比前一句早、同一時間，或離歌詞網站的時間超過 1 分鐘），可能是暫停時按了 ⏎ 或標錯句（現場版本來就差很多的話可以不管）。建議「清除答案」重標，不然「和答案平均差」不準。"
    }

    /// 用歌詞網站的時間當答案: every line's LRC time from LRCLIB as the answer. The song's
    /// lyrics are usually "aligned" (times from the vocals, not the site's), so the LRC is
    /// fetched again and must have exactly these lines.
    private func useSiteTimes() {
        guard let ref = reference else { return }
        let texts = ref.lines.map(\.text)
        siteBusy = true
        siteNote = nil
        Task {
            var times: [Int]?
            if ref.source == "lrclib" {
                times = ref.lines.map(\.t)
            } else {
                var hits = await LrcLib.search(title: ref.trackName, artist: ref.artistName)
                if hits.isEmpty { hits = await LrcLib.search(q: "\(ref.artistName) \(ref.trackName)") }
                for h in hits {
                    guard let s = h.synced else { continue }
                    let p = parseLRC(s)
                    if p.map(\.1) == texts { times = p.map(\.0); break }
                }
            }
            siteBusy = false
            guard let t = times else {
                siteNote = "歌詞網站上找不到跟這份歌詞一模一樣、而且有時間的版本，只能手動標。"
                return
            }
            marks = ref.lines.indices
                .filter { !texts[$0].trimmingCharacters(in: .whitespaces).isEmpty }
                .map { Library.TruthMark(i: $0, text: texts[$0], ms: t[$0], site: true) }
            library.saveTruth(song, marks)
            siteNote = "已用歌詞網站的時間當答案（\(marks.count) 句）。只有同一個錄音版本才準；現場版、MV 版要手動標。"
        }
    }

    /// The line being sung around `ms` by the song's current lyrics timing: the last
    /// line (with words) starting before ms + 2 s. Used only to pick which line ⏎ marks
    /// when the blue line is clearly not the one playing (started mid-song, seeked).
    private func lineAt(_ ms: Int, _ ref: SongLyricsOut) -> Int? {
        let sung = ref.lines.indices.filter { !ref.lines[$0].text.trimmingCharacters(in: .whitespaces).isEmpty }
        return sung.last { ref.lines[$0].t <= ms + 2000 } ?? sung.first
    }

    private func markNext() {
        guard player.isPlaying, let ref = reference else { return }
        let ms = Int(player.position * 1000)
        if marks.contains(where: { $0.site == true }) { marks = []; siteNote = nil }  // start over by ear
        // The blue line is 15 s or more away from what is playing: ⏎ was pressed for
        // another line (playing from the middle without clicking a line first).
        if !ref.lines.indices.contains(next) || abs(ref.lines[next].t - ms) > 15_000,
           let i = lineAt(ms, ref) { next = i }
        guard ref.lines.indices.contains(next) else { return }
        marks.removeAll { $0.i == next }
        marks.append(Library.TruthMark(i: next, text: ref.lines[next].text, ms: ms))
        library.saveTruth(song, marks)
        var n = next + 1
        while ref.lines.indices.contains(n), ref.lines[n].text.trimmingCharacters(in: .whitespaces).isEmpty { n += 1 }
        next = n
    }

    // MARK: - loading / evaluation

    private func reload() {
        results = library.compareResults(song)
        marks = library.truth(song)
        if next == 0, let last = marks.map(\.i).max() { next = last + 1 }
        evaluate()
    }

    /// Each result against the reference lyrics, off the main thread (alignment, edit distance).
    private func evaluate() {
        let ref = reference
        let rs = results
        Task.detached(priority: .userInitiated) {
            var out: [LyricsModel: Eval] = [:]
            let refText = ref?.lines.map(\.text).joined(separator: " ")
            for (m, r) in rs {
                let heardText = r.heard.map(\.text).joined(separator: " ")
                guard let ref, let refText else {
                    out[m] = Eval(errorRate: nil, heardShare: nil, lines: [])
                    continue
                }
                let a = LyricsAligner.align(lines: ref.lines.map(\.text), lrcTimes: ref.lines.map(\.t),
                                            heard: r.heard.flatMap(\.words))
                out[m] = Eval(errorRate: LyricsAligner.errorRate(reference: refText, heard: heardText),
                              heardShare: a.matched, lines: a.lines)
            }
            let done = out
            await MainActor.run { evals = done }
        }
    }
}
