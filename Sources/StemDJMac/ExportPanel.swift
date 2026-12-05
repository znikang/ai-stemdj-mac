import AppKit
import StemCore
import SwiftUI

/// Right-hand panel: pick a format and a folder, then save single stems,
/// all six, the instrumental, or exactly what is audible right now.
struct ExportPanel: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    let song: Song
    @AppStorage("exportFormat") private var formatRaw = ExportFormat.aac.rawValue
    @AppStorage("exportRoot") private var exportRoot = ""
    @State private var busy = false
    @State private var message = ""
    @State private var lastFiles: [URL] = []

    private var format: ExportFormat { ExportFormat(rawValue: formatRaw) ?? .aac }
    private var rootURL: URL {
        exportRoot.isEmpty
            ? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("StemDJ")
            : URL(fileURLWithPath: exportRoot)
    }
    private var folder: URL { rootURL.appendingPathComponent(song.title) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("匯出").font(.headline)
                Spacer()
                Button("在 Finder 顯示分軌") { library.revealStems(song) }
                    .help("App 存的原始分軌（WAV），在這首歌自己的資料夾")
            }
            Picker("格式", selection: $formatRaw) {
                ForEach(ExportFormat.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("單軌（點一下就存）").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(0..<tracks.count, id: \.self) { i in
                    Button { run { try Exporter.exportStems(files, which: [i], song: song.title, labels: labels, format: format, to: folder) } } label: {
                        Text(labels[i]).frame(maxWidth: .infinity)
                    }
                    .tint(kStemColors[tracks[i].stem].opacity(tracks[i].second ? 0.6 : 1))
                    .buttonStyle(.borderedProminent)
                }
            }
            Button { run { try Exporter.exportStems(files, which: Array(files.indices), song: song.title, labels: labels, format: format, to: folder) } } label: {
                Text("全部 \(files.count) 軌").frame(maxWidth: .infinity)
            }
            Button { run { [try Exporter.exportMix(files, which: files.indices.filter { $0 != vocals }, song: song.title, labels: labels, format: format, to: folder)] } } label: {
                Text("伴奏（去人聲）").frame(maxWidth: .infinity)
            }
            Button { run { [try Exporter.exportMix(files, which: [vocals], song: song.title, labels: labels, format: format, to: folder)] } } label: {
                Text("只要人聲").frame(maxWidth: .infinity)
            }
            let audible = player.audible.filter { $0 < files.count }
            Button { run { [try Exporter.exportMix(files, which: audible, song: song.title, labels: labels, format: format, to: folder)] } } label: {
                Text(audible.count == files.count ? "目前混音（\(files.count) 軌全開）" : "目前聽到的：" + audible.map { labels[$0] }.joined(separator: "+"))
                    .lineLimit(2).frame(maxWidth: .infinity)
            }
            .disabled(audible.isEmpty)

            Divider()
            Text("存到").font(.caption).foregroundStyle(.secondary)
            Text(folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                .font(.caption).lineLimit(3).textSelection(.enabled)
            HStack {
                Button("更改資料夾…", action: chooseFolder)
                Button("在 Finder 顯示") {
                    if lastFiles.isEmpty { NSWorkspace.shared.open(rootURL) } else { NSWorkspace.shared.activateFileViewerSelecting(lastFiles) }
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            Spacer()
        }
        .padding(16)
        .disabled(busy)
    }

    private var tracks: [Track] { library.tracks(song) }
    private var files: [URL] { tracks.map(\.file) }
    private var labels: [String] { tracks.map(\.label) }
    private var vocals: Int { tracks.firstIndex { kStemNames[$0.stem] == "vocals" } ?? 3 }

    private func run(_ job: @escaping () throws -> [URL]) {
        busy = true
        message = ""
        Task.detached {
            let result = Result { try job() }
            await MainActor.run {
                busy = false
                switch result {
                case .success(let urls):
                    lastFiles = urls
                    message = "已存 \(urls.count) 個檔案"
                case .failure(let e):
                    message = "匯出失敗：\(e.localizedDescription)"
                }
            }
        }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "選擇"
        if p.runModal() == .OK, let u = p.url { exportRoot = u.path }
    }
}
