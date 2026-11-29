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
            Status(title: song.title, text: "排隊中，前面的歌分完就輪到它。")
        case .separating(let p):
            VStack(spacing: 14) {
                Text(song.title).font(.title2)
                ProgressView(value: p).frame(width: 320)
                Text("分軌中 \(Int(p * 100))%（BS-RoFormer SW，每段 13 秒）").foregroundStyle(.secondary)
                Button("取消") { library.cancel(song) }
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
            Text("長度 \(formatTime(song.duration)) · 分軌花了 \(formatTime(song.separationSeconds))"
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
