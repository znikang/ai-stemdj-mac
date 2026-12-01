import AppKit
import StemCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    @State private var selection: String?
    @State private var importing = false
    @State private var dropTarget = false
    @State private var showRemote = false

    var body: some View {
        NavigationSplitView {
            SongList(selection: $selection)
                .navigationSplitViewColumnWidth(min: 240, ideal: 280)
                .toolbar {
                    ToolbarItem {
                        Button { importing = true } label: { Label("加入歌曲", systemImage: "plus") }
                    }
                    ToolbarItem {
                        Toggle(isOn: $library.chordsEnabled) { Label("抓和弦", systemImage: "music.quarternote.3") }
                            .toggleStyle(.button)
                            .help(library.chordsEnabled ? "分完順便抓和弦（開）" : "分完順便抓和弦（關）")
                    }
                }
        } detail: {
            if let id = selection, let song = library.songs.first(where: { $0.id == id }) {
                SongDetail(song: song)
            } else {
                EmptyState()
            }
        }
        // Right end of the window's toolbar: the sidebar's own toolbar is narrow and
        // pushed these into its » overflow menu.
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if library.hasWork {
                    Button { library.cancelAll() } label: { Label("全部停止", systemImage: "stop.circle") }
                        .help("停止正在分的歌，排隊的也全部取消")
                }
                Button { showRemote = true } label: { Label("手機連線", systemImage: "iphone.radiowaves.left.and.right") }
                    .help("配對碼、已配對的手機")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let audio = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) == true }
            add(audio)
            return !audio.isEmpty
        } isTargeted: { dropTarget = $0 }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .addSongs)) { _ in importing = true }
        .sheet(isPresented: $showRemote) { RemotePanel() }
        .onChange(of: selection) { _, _ in player.close() }
    }

    private func add(_ urls: [URL]) {
        library.add(urls)
        if selection == nil, let first = urls.first, let id = Library.fileID(first) { selection = id }
    }
}

struct EmptyState: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus").font(.system(size: 48)).foregroundStyle(.secondary)
            Text("把歌曲拖進來").font(.title2)
            Text("支援 MP3、M4A、WAV、AIFF、FLAC。會用 BS-RoFormer SW 分成 6 軌：鼓、貝斯、其他、人聲、吉他、鋼琴。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
        }
        .padding()
    }
}

// MARK: - sidebar

struct SongList: View {
    @EnvironmentObject var library: Library
    @Binding var selection: String?

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(library.songs) { song in
                    SongRow(song: song).tag(song.id)
                        .contextMenu {
                            if case .failed = song.status { Button("重新分軌") { library.retry(song) } }
                            if song.status.isBusy || song.status == .queued { Button("停止") { library.cancel(song) } }
                            if song.status == .done { Button("在 Finder 顯示分軌") { library.revealStems(song) } }
                            Button("在 Finder 顯示原始檔") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: song.sourcePath)])
                            }
                            Divider()
                            Button("移除", role: .destructive) {
                                if selection == song.id { selection = nil }
                                library.remove(song)
                            }
                        }
                }
            }
            if !library.modelStatus.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(library.modelStatus).font(.caption)
                }
                .padding(10)
            }
        }
    }
}

struct SongRow: View {
    let song: Song
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(song.title).lineLimit(1)
            switch song.status {
            case .queued:
                Text("排隊中").font(.caption).foregroundStyle(.secondary)
            case .separating(let p):
                ProgressView(value: p).controlSize(.small)
                Text("分軌中 \(Int(p * 100))%").font(.caption).foregroundStyle(.secondary)
            case .done:
                Text((song.bpm.map { String(format: "%.0f BPM · ", $0) } ?? "")
                     + "\(formatTime(song.duration)) · 分軌 \(formatTime(song.separationSeconds))")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed(let m):
                Text(m).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

func formatTime(_ t: Double) -> String {
    let s = Int(t.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}
