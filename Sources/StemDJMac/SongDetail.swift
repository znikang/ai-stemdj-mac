import AppKit
import StemCore
import SwiftUI

struct SongDetail: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song

    var body: some View {
        switch song.status {
        case .done:
            DoneView(song: song)
        case .queued:
            VStack(spacing: 12) {
                Status(title: song.title, text: "排隊中，前面的歌分完就輪到它。")
                Button("停止") { library.cancel(song) }
            }
        case .separating(let p):
            VStack(spacing: 14) {
                Text(song.title).font(.title2)
                ProgressView(value: p).frame(width: 320)
                Text("分軌中 \(Int(p * 100))%（BS-RoFormer SW，每段 13 秒）").foregroundStyle(.secondary)
                Button("停止") { library.cancel(song) }
            }
        case .failed(let m):
            VStack(spacing: 12) {
                Status(title: song.title, text: "分軌失敗：\(m)")
                Button("重新分軌") { library.retry(song) }
            }
        }
    }
}

struct Status: View {
    let title: String
    let text: String
    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.title2)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

private struct StemDisplayRow: Identifiable {
    let index: Int
    let track: Track
    let peaks: [Float]
    var id: URL { track.file }
}

private struct DoneView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song
    @State private var peaks: [[Float]] = []
    @State private var tracks: [Track] = []
    @State private var showDrumGame = false

    private var stemRows: [StemDisplayRow] {
        zip(tracks, peaks.dropLast()).enumerated().map { item in
            StemDisplayRow(index: item.offset, track: item.element.0, peaks: item.element.1)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    transport
                    VStack(spacing: 8) {
                        ForEach(stemRows) { row in
                            StemRow(index: row.index, track: row.track, peaks: row.peaks)
                        }
                        guitarNote
                    }
                    ChordPane(song: song)
                    LyricsPane(song: song)
                    StyleCoverPane(song: song)
                    if let e = player.error { Text(e).foregroundStyle(.red) }
                }
                .padding(20)
            }
            Divider()
            ExportPanel(song: song)
                .frame(width: 260)
        }
        .onAppear(perform: open)
        .onChange(of: song.id) { _, _ in open() }
        .onChange(of: song.guitars) { _, _ in open() }  // the guitar split just finished
        .sheet(isPresented: $showDrumGame, onDismiss: open) {
            DrumGameView(song: song, directory: library.dir(song))
        }
    }

    /// Where the guitar split stands (it runs in the background).
    @ViewBuilder private var guitarNote: some View {
        let side = song.guitarSide.map { "，較少的一邊佔 \(Int($0 * 100))%" } ?? ""
        if library.splittingGuitar.contains(song.id) || song.guitars == nil {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("吉他拆成左右兩軌中…").font(.caption).foregroundStyle(.secondary)
            }
        } else if song.guitars == 1 {
            HStack {
                Text("吉他沒有拆：看起來只有一把，或兩把都在中間（左右兩邊要各佔 \(Int(GuitarSplit.minSide * 100))% 以上\(side)）")
                    .font(.caption).foregroundStyle(.secondary)
                Button("還是拆成兩軌") { library.splitGuitarNow(song, force: true) }.controlSize(.small)
            }
        } else if song.guitars == 2 {
            Text("吉他按左右位置拆成吉他1（左）／吉他2（右）\(side)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func open() {
        if song.guitars == nil { library.splitGuitarNow(song) }  // this one first
        tracks = library.tracks(song)
        peaks = library.trackPeaks(song)
        player.open(song, files: tracks.map(\.file))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(song.title).font(.title2.bold()).lineLimit(1)
                Spacer()
                Button {
                    player.close()
                    showDrumGame = true
                } label: {
                    Label("打鼓遊戲", systemImage: "gamecontroller.fill")
                }
                .buttonStyle(.borderedProminent)
            }
            Text((song.bpm.map { String(format: "%.1f BPM · ", $0) } ?? "")
                 + "長度 \(formatTime(song.duration)) · 分軌花了 \(formatTime(song.separationSeconds))"
                 + (song.separationSeconds > 0 ? String(format: "（%.1f 倍即時）", song.duration / song.separationSeconds) : ""))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var transport: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                Waveform(peaks: peaks.last ?? [], color: .secondary,
                         progress: player.duration > 0 ? player.position / player.duration : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                        player.beginScrub()
                        player.position = max(0, min(1, g.location.x / max(1, geo.size.width))) * player.duration
                    }.onEnded { _ in player.endScrub() })
            }
            .frame(height: 64)
            HStack {
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 28, height: 20)
                }
                .keyboardShortcut(.space, modifiers: [])
                Button { player.seek(to: 0) } label: { Image(systemName: "backward.end.fill") }
                Text("\(formatTime(player.position)) / \(formatTime(player.duration))")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("全部取消靜音") {
                    player.muted = Array(repeating: false, count: player.muted.count)
                    player.solo = Array(repeating: false, count: player.solo.count)
                }
            }
        }
    }
}

private struct StemRow: View {
    @EnvironmentObject var player: PlayerModel
    let index: Int
    let track: Track
    let peaks: [Float]

    var body: some View {
        let active = player.matchesTrack(at: index, file: track.file)
        let audible = active && player.audible.contains(index)
        let color = kStemColors[track.stem].opacity(track.second ? 0.6 : 1)
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(track.label).frame(width: 40, alignment: .leading)
            Waveform(peaks: peaks, color: color.opacity(audible ? 0.9 : 0.25),
                     progress: player.duration > 0 ? player.position / player.duration : 0)
                .frame(height: 40)
            Toggle("M", isOn: Binding(get: { player.isMuted(at: index, file: track.file) }, set: { player.setMuted($0, at: index, file: track.file) }))
                .toggleStyle(.button).help("靜音")
            Toggle("S", isOn: Binding(get: { player.isSolo(at: index, file: track.file) }, set: { player.setSolo($0, at: index, file: track.file) }))
                .toggleStyle(.button).help("獨奏")
            Slider(value: Binding(get: { player.volume(at: index, file: track.file) }, set: { player.setVolume($0, at: index, file: track.file) }), in: 0...1)
                .frame(width: 90)
        }
        .padding(8)
        .disabled(!active)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }
}

struct Waveform: View {
    let peaks: [Float]
    let color: Color
    let progress: Double

    var body: some View {
        Canvas { ctx, size in
            guard !peaks.isEmpty else { return }
            let mid = size.height / 2
            let w = size.width / CGFloat(peaks.count)
            var path = Path()
            for (i, p) in peaks.enumerated() {
                let h = max(1, CGFloat(p) * size.height * 0.95)
                path.addRect(CGRect(x: CGFloat(i) * w, y: mid - h / 2, width: max(1, w * 0.8), height: h))
            }
            ctx.fill(path, with: .color(color))
            let x = size.width * CGFloat(progress)
            ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.primary))
        }
    }
}

/// Karaoke lyrics: current line large, sung part of it coloured word by word.
private struct LyricsPane: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song
    @State private var lyrics: SongLyricsOut?
    @State private var searching = false
    @State private var showAll = false
    @State private var comparing = false
    /// 字級: the line being sung, in points (the others are smaller). Remembered.
    @AppStorage("lyricsFontSize") private var fontSize: Double = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("歌詞").font(.headline)
                Text(sourceText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let l = lyrics, !l.lines.isEmpty {
                    Button("全部歌詞") { showAll = true }.help("跳出來捲動看整首，點一行跳到那裡")
                }
                Button { fontSize = max(18, fontSize - 4) } label: { Text("A−") }
                    .help("字小一點").disabled(fontSize <= 18)
                Button { fontSize = min(64, fontSize + 4) } label: { Text("A+") }
                    .help("字大一點").disabled(fontSize >= 64)
                if song.lyrics != "pending" {
                    Button("搜尋歌詞") { searching = true }
                        .disabled(song.status != .done)
                    Button(lyrics == nil ? "找歌詞" : "重新對時間") { library.redoLyrics(song) }
                    Button("比較模型") { comparing = true }
                        .disabled(song.status != .done)
                        .help("用不同的歌詞辨識模型各跑一次，比速度和準度")
                }
            }
            if let l = lyrics, !l.lines.isEmpty {
                let ms = Int(player.position * 1000)
                let cur = l.lineAt(ms)
                VStack(alignment: .leading, spacing: fontSize * 0.35) {
                    ForEach(window(l, cur), id: \.self) { i in
                        line(l, i, now: ms, current: i == cur)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // Room for the whole window, so the lines below don't jump as it scrolls.
                .frame(maxWidth: .infinity, minHeight: fontSize * 6.5, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture { showAll = true }  // as on the phones: the whole lyrics, to scroll
                .help("點一下看整首歌詞")
            } else {
                Text(emptyText).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .onAppear { lyrics = library.lyrics(song) }
        .sheet(isPresented: $searching) { LyricsSearchSheet(song: song, current: lyrics) }
        .sheet(isPresented: $comparing) { CompareSheet(song: song, lyrics: $lyrics) }
        .sheet(isPresented: $showAll) {
            if lyrics != nil { AllLyricsSheet(song: song, lyrics: $lyrics, fontSize: fontSize) }
        }
        .onChange(of: song.lyrics) { _, _ in lyrics = library.lyrics(song) }
        .onChange(of: song.id) { _, _ in lyrics = library.lyrics(song) }
    }

    private var sourceText: String {
        guard let l = lyrics else { return "" }
        let how = l.model.map { " · \($0)" } ?? ""  // which recognizer, how long
        switch l.source {
        case "aligned": return "LRCLIB 歌詞 · 時間對人聲（\(Int(l.matched * 100))% 對上）" + how
        case "lrclib": return "LRCLIB（逐行時間）" + how
        default: return "聽寫（可能有錯字）" + (l.note.map { " · \($0)" } ?? "") + how
        }
    }

    private var emptyText: String {
        if song.lyrics == "pending" { return library.lyricsStatus[song.id] ?? "等待中…" }
        if song.lyrics == "none" { return "找不到歌詞，人聲也聽不出字。" }
        if let s = song.lyrics, s.hasPrefix("failed") { return "做歌詞失敗：\(s.dropFirst(8))" }
        return library.lyricsEnabled ? "排隊中…" : "設定裡關了自動歌詞，可以按「找歌詞」。"
    }

    /// The previous line, the current one and the next four.
    private func window(_ l: SongLyricsOut, _ cur: Int?) -> [Int] {
        let c = cur ?? -1
        let lo = max(0, c - 1), hi = min(l.lines.count, max(c, 0) + 5)
        return lo < hi ? Array(lo..<hi) : []
    }

    private func karaoke(_ ln: LyricLineOut, now: Int) -> Text { karaokeText(ln, now: now) }

    @ViewBuilder
    private func line(_ l: SongLyricsOut, _ i: Int, now: Int, current: Bool) -> some View {
        let ln = l.timedLine(i)
        if current && !ln.words.isEmpty {
            karaoke(ln, now: now).font(.system(size: fontSize, weight: .bold))
        } else {
            Text(ln.text)
                .font(current ? .system(size: fontSize, weight: .bold) : .system(size: fontSize * 0.6))
                .foregroundStyle(current ? .primary : .secondary)
        }
    }
}

/// Words already sung in the vocals colour; Latin words keep their spaces.
private func karaokeText(_ ln: LyricLineOut, now: Int) -> Text {
    var t = Text("")
    for w in ln.words {
        let latin = (w.w.unicodeScalars.first?.value ?? 0) < 0x2E80
        t = t + Text(latin ? w.w + " " : w.w).foregroundColor(now >= w.t + w.d / 2 ? kStemColors[3] : .primary)
    }
    return t
}

/// The whole lyrics in a window of their own (as the phones' lyrics sheet): every
/// line with its time, the one being sung lit and kept in view (unless 自動捲動 is
/// off), a click on a line plays from there. Timing by hand, as on the phones:
/// 早／晚 0.1 秒 for the whole song, and 「這行從現在開始」 marks (right-click a
/// line, or ⏎ for the line starting nearest now) — between marks the timing is
/// stretched, which fixes stretches that run early or late.
private struct AllLyricsSheet: View {
    @EnvironmentObject var player: PlayerModel
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @Binding var lyrics: SongLyricsOut?
    let fontSize: Double
    @AppStorage("lyricsFollow") private var follow = true

    private func save(_ l: SongLyricsOut) {
        lyrics = l
        library.saveLyrics(song, l)
    }

    /// ⏎: the line whose start is nearest the play position now starts now.
    private func markNearest(_ l: SongLyricsOut, ms: Int) {
        let cur = l.lineAt(ms) ?? 0
        let candidates = [cur, cur + 1].filter { l.lines.indices.contains($0) }
        guard let i = candidates.min(by: { abs(l.time(of: $0) - ms) < abs(l.time(of: $1) - ms) }) else { return }
        save(l.withAnchor(i, at: ms))
    }

    var body: some View {
        if let l = lyrics {
            content(l)
        }
    }

    private func content(_ l: SongLyricsOut) -> some View {
        let ms = Int(player.position * 1000)
        let cur = l.lineAt(ms)
        let pinned = Set((l.anchors ?? []).compactMap { $0.first })
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(song.title).font(.headline).lineLimit(1)
                Spacer()
                Toggle("自動捲動", isOn: $follow).toggleStyle(.checkbox)
                Button(player.isPlaying ? "暫停" : "播放") { player.togglePlay() }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12).padding(.top, 12)
            HStack(spacing: 8) {
                Text(String(format: "整首 %+.1f 秒", Double(l.offsetMs ?? 0) / 1000)).monospacedDigit()
                Button("早 0.1") { var n = l; n.offsetMs = (l.offsetMs ?? 0) - 100; save(n) }
                Button("晚 0.1") { var n = l; n.offsetMs = (l.offsetMs ?? 0) + 100; save(n) }
                Divider().frame(height: 16)
                Button("這行開始了 ⏎") { markNearest(l, ms: ms) }
                    .keyboardShortcut(.defaultAction)
                    .help("聽到一行開始唱時按（或對那行按右鍵）：那行從現在開始，前後自動拉伸")
                if !(l.anchors ?? []).isEmpty || (l.offsetMs ?? 0) != 0 {
                    Button("清除") { var n = l; n.anchors = nil; n.offsetMs = nil; save(n) }
                        .help("清除對準點和微調，回到自動對的時間")
                }
                Spacer()
            }
            .font(.callout)
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: fontSize * 0.35) {
                        ForEach(0..<l.lines.count, id: \.self) { i in
                            let ln = l.timedLine(i)
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(String(format: "%d:%02d", max(0, ln.t) / 60_000, max(0, ln.t) / 1000 % 60))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                Group {
                                    if i == cur && !ln.words.isEmpty {
                                        karaokeText(ln, now: ms).font(.system(size: fontSize, weight: .bold))
                                    } else {
                                        Text(ln.text.isEmpty ? "♪" : ln.text)
                                            .font(i == cur ? .system(size: fontSize, weight: .bold) : .system(size: fontSize * 0.65))
                                            .foregroundStyle(i == cur ? .primary : .secondary)
                                    }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                if pinned.contains(i) { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.orange) }
                            }
                            .id(i)
                            .contentShape(Rectangle())
                            .onTapGesture { player.seek(to: Double(ln.t) / 1000) }
                            .contextMenu {
                                Button("這行從現在開始") { save(l.withAnchor(i, at: Int(player.position * 1000))) }
                                if pinned.contains(i) {
                                    Button("拿掉這個對準點") {
                                        var n = l
                                        n.anchors = (l.anchors ?? []).filter { $0.first != i }
                                        save(n)
                                    }
                                }
                            }
                        }
                    }
                    .padding(20)
                }
                .onAppear { if let c = cur { proxy.scrollTo(c, anchor: .center) } }
                .onChange(of: cur) { _, c in
                    guard follow, let c else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(c, anchor: .center) }
                }
            }
            Text("點一行跳到那裡。聽到某行開始唱時按 ⏎（或右鍵「這行從現在開始」）標對準點，可以標好幾個，中間會自動拉伸。")
                .font(.caption).foregroundStyle(.secondary)
                .padding(10)
        }
        .frame(minWidth: 560, idealWidth: 760, minHeight: 540, idealHeight: 820)
    }
}

/// Lays children out left to right, wrapping to the next row (words of a lyric line).
struct WordFlow: Layout {
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > width { y += row + lineSpacing; x = 0; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
            maxX = max(maxX, x)
        }
        return CGSize(width: min(maxX, width), height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += row + lineSpacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}

/// Chord chart by bars (4 beats a bar, from the drums' beat grid): the bar that
/// plays now is lit; intros / interludes / outros get labelled rows.
private struct ChordPane: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song
    @State private var chords: SongChords?
    @State private var bars: [ChordBar] = []
    @State private var rows: [ChordRow] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("和弦").font(.headline)
                if let k = chords?.key { Text("調性 \(k.name)").font(.headline).foregroundStyle(kStemColors[2]) }
                Spacer()
                chordButton
            }
            if !rows.isEmpty {
                let cur = bars.lastIndex { $0.t <= player.position } ?? 0
                let row = rows.firstIndex { $0.bars.contains(cur) } ?? 0
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(max(0, row - 1)...min(rows.count - 1, row + 3), id: \.self) { r in
                        rowView(rows[r], current: cur)
                    }
                }
            } else if let c = chords, !c.chords.isEmpty {
                Text("這首沒有穩定的拍子，沒辦法分小節。").font(.callout).foregroundStyle(.secondary)
            } else if song.chords == nil {
                Text("還沒抓和弦，可以按「抓和弦」。").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .onAppear(perform: load)
        .onChange(of: song.chords) { _, _ in load() }
        .onChange(of: song.id) { _, _ in load() }
    }

    private func load() {
        chords = library.chords(song)
        if let c = chords, let b = library.beats(song) {
            bars = ChordChart.bars(c.chords, beats: b.beats, downbeat: b.downbeat, duration: song.duration,
                                   singing: { c.singing(from: $0, to: $1) })
        } else {
            bars = []
        }
        rows = ChordChart.rows(bars)
    }

    private func rowView(_ row: ChordRow, current: Int) -> some View {
        let idx = row.bars
        return VStack(alignment: .leading, spacing: 3) {
            if let label = row.label {
                Text(label).font(.caption.bold()).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            HStack(spacing: 0) {
                ForEach(idx, id: \.self) { i in
                    let b = bars[i]
                    Text(b.chords.isEmpty ? "—" : b.chords.joined(separator: "  "))
                        .font(.title3.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(i == current ? Color.white : (b.chords.isEmpty ? Color.secondary : kStemColors[2]))
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(i == current ? kStemColors[2].opacity(0.85) : Color.clear)
                        .overlay(alignment: .leading) { Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 1) }
                        .contentShape(Rectangle())
                        .onTapGesture { player.seek(to: b.t) }
                }
                ForEach(0..<max(0, 4 - idx.count), id: \.self) { _ in
                    Color.clear.frame(maxWidth: .infinity, minHeight: 36)
                }
            }
            .overlay(alignment: .trailing) { Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 1) }
        }
    }

    @ViewBuilder
    private var chordButton: some View {
        switch song.chords {
        case .some("pending"), .some("want"):
            ProgressView().controlSize(.small)
            Text(library.chordsStatus[song.id] ?? "等著抓和弦…").font(.caption).foregroundStyle(.secondary)
        default:
            if let s = song.chords, s.hasPrefix("failed") {
                Text("抓和弦失敗：\(s.dropFirst(8))").font(.caption).foregroundStyle(.red).lineLimit(1)
            }
            Button(chords == nil ? "抓和弦" : "重抓和弦") { library.redoChords(song) }
                .disabled(song.status != .done)
        }
    }

}

/// Search LRCLIB by hand (title / artist, or a line that was sung) and pick the
/// right lyrics; they are timed against what Whisper already heard.
private struct LyricsSearchSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let song: Song
    let current: SongLyricsOut?
    @State private var title = ""
    @State private var artist = ""
    @State private var line = ""
    @State private var hits: [LrcHit]?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("搜尋歌詞（LRCLIB）").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("歌名")
                    TextField("歌名", text: $title).onSubmit { search(byLine: false) }
                }
                GridRow {
                    Text("歌手")
                    TextField("可以空白", text: $artist).onSubmit { search(byLine: false) }
                }
            }
            HStack {
                Button(busy ? "搜尋中…" : "搜尋") { search(byLine: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.isEmpty || busy)
                Text("預設帶入的是檔名，可以改成原文歌名。").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                TextField("不知道歌名？打一句聽到的歌詞", text: $line).onSubmit { search(byLine: true) }
                Button("用歌詞找歌") { search(byLine: true) }.disabled(line.isEmpty || busy)
            }
            if let hits {
                if hits.isEmpty {
                    Text("沒找到。試試只填歌名，或換成原文歌名。").foregroundStyle(.secondary)
                } else {
                    List(hits) { h in
                        Button {
                            library.pickLyrics(song, h)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(h.trackName) · \(h.artistName)")
                                Text(fmt(h.duration) + "（這首 \(fmt(song.duration))）"
                                     + (h.synced != nil ? " · 有時間軸" : " · 純文字（用人聲對時間）"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(minHeight: 220)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            let f = library.fileTags(song)
            title = current.map(\.trackName).flatMap { $0.isEmpty ? nil : $0 } ?? f.title
            artist = current.map(\.artistName).flatMap { $0.isEmpty ? nil : $0 } ?? f.artist
        }
    }

    private func search(byLine: Bool) {
        busy = true
        Task {
            hits = await library.searchLyrics(title: byLine ? "" : title, artist: byLine ? "" : artist,
                                              line: byLine ? line : "", duration: song.duration)
            busy = false
        }
    }

    private func fmt(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}
