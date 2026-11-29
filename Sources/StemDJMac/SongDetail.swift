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

private struct DoneView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song
    @State private var peaks: [[Float]] = []

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    transport
                    VStack(spacing: 8) {
                        ForEach(0..<min(6, max(0, peaks.count - 1)), id: \.self) { i in
                            StemRow(index: i, peaks: peaks[i])
                        }
                    }
                    LyricsPane(song: song)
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
    }

    private func open() {
        peaks = library.peaks(song)
        player.open(song, files: library.stemFiles(song))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(song.title).font(.title2.bold()).lineLimit(1)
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
    let peaks: [Float]

    var body: some View {
        let audible = player.audible.contains(index)
        HStack(spacing: 10) {
            Circle().fill(kStemColors[index]).frame(width: 10, height: 10)
            Text(kStemLabels[index]).frame(width: 40, alignment: .leading)
            Waveform(peaks: peaks, color: kStemColors[index].opacity(audible ? 0.9 : 0.25),
                     progress: player.duration > 0 ? player.position / player.duration : 0)
                .frame(height: 40)
            Toggle("M", isOn: Binding(get: { player.muted[index] }, set: { player.muted[index] = $0 }))
                .toggleStyle(.button).help("靜音")
            Toggle("S", isOn: Binding(get: { player.solo[index] }, set: { player.solo[index] = $0 }))
                .toggleStyle(.button).help("獨奏")
            Slider(value: Binding(get: { Double(player.volume[index]) }, set: { player.volume[index] = Float($0) }), in: 0...1)
                .frame(width: 90)
        }
        .padding(8)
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
    @State private var chords: SongChords?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("歌詞").font(.headline)
                if let k = chords?.key { Text("調性 \(k.name)").font(.headline).foregroundStyle(kStemColors[2]) }
                Text(sourceText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                chordButton
                if song.lyrics != "pending" {
                    Button(lyrics == nil ? "找歌詞" : "重新對時間") { library.redoLyrics(song) }
                }
            }
            if let l = lyrics, !l.lines.isEmpty {
                let ms = Int(player.position * 1000)
                let cur = l.lines.lastIndex(where: { $0.t <= ms })
                VStack(alignment: .leading, spacing: chords == nil ? 8 : 18) {  // room for the chord row
                    ForEach(window(l, cur), id: \.self) { i in
                        line(l, i, now: ms, current: i == cur)
                            .onTapGesture { player.seek(to: Double(l.lines[i].t) / 1000) }
                    }
                }
            } else {
                Text(emptyText).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .onAppear { lyrics = library.lyrics(song); chords = library.chords(song) }
        .onChange(of: song.lyrics) { _, _ in lyrics = library.lyrics(song) }
        .onChange(of: song.chords) { _, _ in chords = library.chords(song) }
        .onChange(of: song.id) { _, _ in lyrics = library.lyrics(song); chords = library.chords(song) }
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

    /// Line `i` as characters with the chords that start on them (pauses get chord cells of their own).
    private func sheet(_ l: SongLyricsOut, _ i: Int) -> [SheetCell] {
        guard let c = chords else { return [] }
        let end = i + 1 < l.lines.count ? l.lines[i + 1].t : Int.max / 2
        return ChordSheet.cells(words: l.lines[i].words, from: l.lines[i].t, to: end, chords: c.chords)
    }

    /// Minimum widths (pt, 0 = natural) so a chord name never runs into the next one:
    /// a character carrying a chord is widened only when the next chord would start
    /// under its name; pause cells are as wide as their chord name.
    private func widths(_ cells: [SheetCell], fontSize: CGFloat) -> [CGFloat] {
        func label(_ name: String) -> CGFloat { CGFloat(name.count) * 8.5 + 10 }
        func glyph(_ c: SheetCell) -> CGFloat {
            if c.isGap { return label(c.chord ?? "") }
            if c.text == " " { return fontSize * 0.3 }
            return (c.text.unicodeScalars.first?.value ?? 0) < 0x2E80 ? fontSize * 0.6 : fontSize
        }
        let base = cells.map(glyph)
        var w = cells.map { $0.isGap ? glyph($0) : 0 }
        for k in cells.indices where !cells[k].isGap {
            guard let name = cells[k].chord else { continue }
            var room: CGFloat = 0
            var m = k
            repeat { room += base[m]; m += 1 } while m < cells.count && cells[m].chord == nil
            if m < cells.count && room < label(name) { w[k] = base[k] + label(name) - room }
        }
        return w
    }

    /// Chord names of a line without word timing, in order.
    private func chordsOfLine(_ l: SongLyricsOut, _ i: Int) -> String {
        guard let c = chords else { return "" }
        let t0 = Double(l.lines[i].t) / 1000
        let t1 = i + 1 < l.lines.count ? Double(l.lines[i + 1].t) / 1000 : .infinity
        return c.chords.filter { $0.root >= 0 && $0.t >= t0 - 0.05 && $0.t < t1 - 0.05 }.map(\.name).joined(separator: "   ")
    }

    private var sourceText: String {
        guard let l = lyrics else { return "" }
        switch l.source {
        case "aligned": return "LRCLIB 歌詞 · 時間對人聲（\(Int(l.matched * 100))% 對上）"
        case "lrclib": return "LRCLIB（逐行時間）"
        default: return "Whisper 聽寫（可能有錯字）"
        }
    }

    private var emptyText: String {
        if song.lyrics == "pending" { return library.lyricsStatus[song.id] ?? "等待中…" }
        if song.lyrics == "none" { return "找不到歌詞，人聲也聽不出字。" }
        if let s = song.lyrics, s.hasPrefix("failed") { return "做歌詞失敗：\(s.dropFirst(8))" }
        return library.lyricsEnabled ? "排隊中…" : "設定裡關了自動歌詞，可以按「找歌詞」。"
    }

    /// The previous line, the current one and the next three.
    private func window(_ l: SongLyricsOut, _ cur: Int?) -> [Int] {
        let c = cur ?? -1
        let lo = max(0, c - 1), hi = min(l.lines.count, max(c, 0) + 4)
        return lo < hi ? Array(lo..<hi) : []
    }

    /// Words already sung in the vocals colour; Latin words keep their spaces.
    private func karaoke(_ ln: LyricLineOut, now: Int) -> Text {
        var t = Text("")
        for w in ln.words {
            let latin = (w.w.unicodeScalars.first?.value ?? 0) < 0x2E80
            t = t + Text(latin ? w.w + " " : w.w).foregroundColor(now >= w.t + w.d / 2 ? kStemColors[3] : .primary)
        }
        return t
    }

    @ViewBuilder
    private func line(_ l: SongLyricsOut, _ i: Int, now: Int, current: Bool) -> some View {
        let ln = l.lines[i]
        if chords != nil && !ln.words.isEmpty {
            // Chords float above the characters they start on (like a songbook): the
            // lyric keeps its own spacing, the chord names don't push it apart.
            let cells = sheet(l, i)
            let size: CGFloat = current ? 20 : 13
            let w = widths(cells, fontSize: size)
            WordFlow(spacing: 0, lineSpacing: 12) {
                ForEach(Array(cells.enumerated()), id: \.offset) { k, c in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(" ").font(.callout.bold())
                        Text(c.isGap ? " " : c.text)
                            .font(current ? .title3.bold() : .body)
                            .foregroundStyle(current ? (now >= c.t + c.d / 2 ? kStemColors[3] : .primary) : .secondary)
                    }
                    .frame(minWidth: w[k], alignment: .leading)
                    .overlay(alignment: .topLeading) {
                        if let ch = c.chord {
                            Text(ch).font(.callout.bold()).foregroundStyle(kStemColors[2]).fixedSize()
                        }
                    }
                }
            }
        } else if chords != nil {
            VStack(alignment: .leading, spacing: 3) {
                let names = chordsOfLine(l, i)
                if !names.isEmpty { Text(names).font(.callout.bold()).foregroundStyle(kStemColors[2]) }
                Text(ln.text)
                    .font(current ? .title3.bold() : .body)
                    .foregroundStyle(current ? .primary : .secondary)
            }
        } else if current && !ln.words.isEmpty {
            karaoke(ln, now: now).font(.title3.bold())
        } else {
            Text(ln.text)
                .font(current ? .title3.bold() : .body)
                .foregroundStyle(current ? .primary : .secondary)
        }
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
