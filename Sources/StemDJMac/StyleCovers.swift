import AVFoundation
import AppKit
import StemCore
import SwiftUI

/// One 改風格 version of a song (covers/<id>.m4a in the song's folder, listed in covers.json).
struct StyleCover: Codable, Identifiable, Equatable {
    var id: String
    var style: String
    var strength: Double
    var sung: Bool
    /// true = the whole song was the reference; false/nil = the vocals only
    var fullMix: Bool?
    /// instruments asked for (ACE-Step track names); nil = an old cover-mode version
    var tracks: [String]?
    var createdAt: Date
    var seconds: Double
    var file: String
}

/// Makes and keeps the 改風格 versions (ACE-Step cover), one at a time.
@MainActor
final class StyleCoverWorker: ObservableObject {
    static let shared = StyleCoverWorker()

    /// song id -> what is happening now
    @Published var status: [String: String] = [:]
    @Published var progress: [String: Double] = [:]
    @Published private(set) var revision = 0
    private var task: Task<Void, Never>?
    private var running: String?

    /// ACE-Step track names offered as instruments, with their labels.
    static let instruments: [(name: String, label: String)] = [
        ("guitar", "吉他"), ("keyboard", "鋼琴／鍵盤"), ("bass", "貝斯"), ("drums", "鼓"),
        ("strings", "弦樂"), ("brass", "銅管"), ("woodwinds", "木管"), ("synth", "合成器"), ("percussion", "打擊樂"),
    ]

    static let presets: [(label: String, caption: String, tracks: [String])] = [
        ("木吉他", "acoustic guitar only, unplugged, fingerstyle, intimate, no drums, no electric guitar", ["guitar"]),
        ("鋼琴", "solo piano accompaniment, emotional, acoustic grand piano, no drums", ["keyboard"]),
        ("爵士", "smooth jazz, piano trio, upright bass, brushed drums, warm", ["keyboard", "bass", "drums"]),
        ("Bossa nova", "bossa nova, nylon guitar, soft percussion, relaxed", ["guitar", "percussion", "bass"]),
        ("Lo-fi", "lo-fi hip hop, mellow, vinyl crackle, soft drums, electric piano", ["keyboard", "drums", "bass"]),
        ("弦樂", "orchestral strings, cinematic, lush", ["strings"]),
        ("搖滾", "rock band, distorted electric guitars, powerful drums, bass", ["guitar", "bass", "drums"]),
        ("EDM", "EDM, festival, big synth leads, four on the floor", ["synth", "drums", "bass"]),
        ("R&B", "contemporary R&B, smooth groove, warm bass, electric piano", ["keyboard", "bass", "drums"]),
        ("8-bit", "8-bit chiptune, retro video game, square waves", ["synth"]),
    ]

    func folder(_ library: Library, _ s: Song) -> URL { library.dir(s).appendingPathComponent("covers", isDirectory: true) }
    private func listURL(_ library: Library, _ s: Song) -> URL { folder(library, s).appendingPathComponent("covers.json") }

    func covers(_ library: Library, _ s: Song) -> [StyleCover] {
        guard let d = try? Data(contentsOf: listURL(library, s)) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return ((try? dec.decode([StyleCover].self, from: d)) ?? []).sorted { $0.createdAt > $1.createdAt }
    }

    private func save(_ list: [StyleCover], _ library: Library, _ s: Song) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try? FileManager.default.createDirectory(at: folder(library, s), withIntermediateDirectories: true)
        try? enc.encode(list).write(to: listURL(library, s))
        revision += 1
    }

    func delete(_ c: StyleCover, _ library: Library, _ s: Song) {
        try? FileManager.default.removeItem(at: folder(library, s).appendingPathComponent(c.file))
        save(covers(library, s).filter { $0.id != c.id }, library, s)
    }

    var busy: Bool { running != nil }

    func cancel() { task?.cancel() }

    /// The song's lyrics as plain lines (nil = none), and their language.
    static func lyrics(_ library: Library, _ s: Song) -> (text: String, language: String)? {
        guard let d = try? Data(contentsOf: library.lyricsURL(s)),
              let l = try? JSONDecoder().decode(SongLyricsOut.self, from: d) else { return nil }
        let text = l.lines.map(\.text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return nil }
        var kana = 0, han = 0, hangul = 0, latin = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF: kana += 1
            case 0x4E00...0x9FFF: han += 1
            case 0xAC00...0xD7AF: hangul += 1
            default: if u.isASCII && CharacterSet.letters.contains(u) { latin += 1 }
            }
        }
        let lang = kana * 10 >= max(1, kana + han) && kana > 0 ? "ja" : hangul > han ? "ko" : han > 0 && han * 3 >= latin ? "zh" : "en"
        return (text, lang)
    }

    /// "Am" -> "A minor", "Eb" -> "Eb major" (ACE-Step's keyscale), nil if unknown.
    static func keyscale(_ k: String?) -> String? {
        guard let k, !k.isEmpty else { return nil }
        return k.hasSuffix("m") ? String(k.dropLast()) + " minor" : k + " major"
    }

    /// Keeps the song's vocals stem and has ACE-Step add a new band (`tracks`, `caption`),
    /// then saves the result as a new version.
    func start(_ library: Library, _ s: Song, caption: String, tracks: [String]) {
        guard running == nil else { return }
        let id = s.id
        running = id
        status[id] = "準備中…"
        progress[id] = 0
        let vocalsIndex = kStemNames.firstIndex(of: "vocals") ?? 3
        let vocals = library.stemFiles(s)[vocalsIndex]
        let lyrics = Self.lyrics(library, s)
        let bpm = s.bpm
        let key = Self.keyscale(s.key)
        let outDir = folder(library, s)
        task = Task { [weak self] in
            let report: @Sendable (String) -> Void = { m in Task { @MainActor in self?.status[id] = m } }
            let prog: @Sendable (Double) -> Void = { p in Task { @MainActor in self?.progress[id] = p } }
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString)")
            do {
                guard FileManager.default.fileExists(atPath: vocals.path) else { throw CohereEngine.Failure.step("找不到人聲軌，要先分軌") }
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: work) }
                let wav = work.appendingPathComponent("out.wav")
                let r = try await AceStepEngine.complete(vocals: vocals, output: wav, caption: caption, tracks: tracks,
                                                         lyrics: lyrics?.text, language: lyrics?.language ?? "unknown",
                                                         bpm: bpm, key: key, status: report, progress: prog)
                report("存檔中…")
                let cid = String(UUID().uuidString.prefix(8))
                let file = "\(cid).m4a"
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                try await Task.detached(priority: .userInitiated) {
                    try AudioIO.writeM4a(try AudioIO.decode(wav), to: outDir.appendingPathComponent(file))
                }.value
                await MainActor.run {
                    guard let self else { return }
                    var list = self.covers(library, s)
                    list.append(StyleCover(id: cid, style: caption, strength: 1, sung: true, fullMix: nil, tracks: tracks,
                                           createdAt: Date(), seconds: r.seconds, file: file))
                    self.save(list, library, s)
                    self.status[id] = nil
                }
            } catch is CancellationError {
                await MainActor.run { self?.status[id] = nil }
            } catch {
                let m = Task.isCancelled ? nil : "失敗：\(error.localizedDescription)"
                await MainActor.run { self?.status[id] = m }
            }
            await MainActor.run {
                self?.running = nil
                self?.progress[id] = nil
            }
        }
    }
}

/// 改風格 under the lyrics: the versions made so far, and a button to make another.
struct StyleCoverPane: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var player: PlayerModel
    @ObservedObject private var worker = StyleCoverWorker.shared
    let song: Song
    @State private var making = false
    @State private var playing: String?
    @State private var audio: AVAudioPlayer?

    var body: some View {
        let list = worker.covers(library, song)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("改風格").font(.headline)
                Text("AI（ACE-Step），測試中").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("新增版本…") { making = true }.disabled(worker.busy)
            }
            if let s = worker.status[song.id] {
                HStack(spacing: 8) {
                    if let p = worker.progress[song.id], !s.hasPrefix("失敗") {
                        ProgressView(value: p).frame(width: 120)
                    }
                    Text(s).font(.caption).foregroundStyle(s.hasPrefix("失敗") ? .red : .secondary).lineLimit(8).textSelection(.enabled)
                    Spacer()
                    if worker.busy && !s.hasPrefix("失敗") { Button("停止") { worker.cancel() }.controlSize(.small) }
                    else if s.hasPrefix("失敗") { Button("關掉") { worker.status[song.id] = nil }.controlSize(.small) }
                }
            }
            if list.isEmpty && worker.status[song.id] == nil {
                Text("保留原唱，用 AI 照你選的風格重新編一套伴奏（例如只剩木吉他）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(list) { c in
                HStack(spacing: 8) {
                    Button { toggle(c) } label: {
                        Image(systemName: playing == c.id ? "pause.fill" : "play.fill").frame(width: 20)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.style).lineLimit(1)
                        Text((c.tracks.map { t in "原唱＋" + (t.isEmpty ? "AI 自選樂器" : t.compactMap { n in StyleCoverWorker.instruments.first { $0.name == n }?.label }.joined(separator: "、")) }
                              ?? "舊版改編（貼近原曲 \(Int(c.strength * 100))%）") + " · 生成 \(formatTime(c.seconds))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([worker.folder(library, song).appendingPathComponent(c.file)]) } label: {
                        Image(systemName: "folder")
                    }.help("在 Finder 顯示")
                    Button(role: .destructive) {
                        if playing == c.id { audio?.stop(); playing = nil }
                        worker.delete(c, library, song)
                    } label: { Image(systemName: "trash") }.help("刪除這個版本")
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            }
        }
        .sheet(isPresented: $making) { StyleCoverSheet(song: song) }
        .onChange(of: song.id) { _, _ in audio?.stop(); playing = nil }
        .onDisappear { audio?.stop(); playing = nil }
    }

    private func toggle(_ c: StyleCover) {
        if playing == c.id { audio?.stop(); playing = nil; return }
        audio?.stop()
        if player.isPlaying { player.togglePlay() }
        let url = worker.folder(library, song).appendingPathComponent(c.file)
        guard let a = try? AVAudioPlayer(contentsOf: url) else { return }
        a.play()
        audio = a
        playing = c.id
    }
}

/// Pick the style and the instruments for the new band.
private struct StyleCoverSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @AppStorage("coverStyle3") private var caption = StyleCoverWorker.presets[0].caption
    @AppStorage("coverTracks") private var tracksRaw = StyleCoverWorker.presets[0].tracks.joined(separator: ",")

    private var tracks: [String] { tracksRaw.split(separator: ",").map(String.init) }

    var body: some View {
        let hasVocals = FileManager.default.fileExists(atPath: library.stemFiles(song)[kStemNames.firstIndex(of: "vocals") ?? 3].path)
        VStack(alignment: .leading, spacing: 14) {
            Text("改風格：\(song.title)").font(.title3.bold())
            Text("保留原唱人聲，AI 照下面的設定重新編伴奏。").foregroundStyle(.secondary)
            Text("風格").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 6) {
                ForEach(StyleCoverWorker.presets, id: \.label) { p in
                    Button(p.label) { caption = p.caption; tracksRaw = p.tracks.joined(separator: ",") }
                        .buttonStyle(.bordered)
                        .tint(caption == p.caption ? .accentColor : nil)
                }
            }
            TextField("用英文描述想要的伴奏，例如：acoustic guitar only, fingerstyle, no drums", text: $caption, axis: .vertical)
                .lineLimit(2...4)
            Text("英文描述效果最好：曲風、樂器、氣氛；不要的也寫出來（no drums）。").font(.caption).foregroundStyle(.secondary)
            Text("樂器").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 6) {
                ForEach(StyleCoverWorker.instruments, id: \.name) { ins in
                    Toggle(ins.label, isOn: Binding(
                        get: { tracks.contains(ins.name) },
                        set: { on in
                            var t = tracks.filter { $0 != ins.name }
                            if on { t.append(ins.name) }
                            tracksRaw = t.joined(separator: ",")
                        }))
                    .toggleStyle(.button)
                }
            }
            Text(tracks.isEmpty ? "沒選樂器：讓 AI 自己決定。" : "只會加這些樂器。").font(.caption).foregroundStyle(.secondary)
            if !hasVocals {
                Text("這首沒有人聲軌，要先分軌。").font(.caption).foregroundStyle(.red)
            }
            if !AceStepEngine.isPrepared {
                Text("第一次使用要下載 Python 套件（約 1.2 GB）和模型（約 10 GB），要等一段時間；之後就不用。")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                Text("第一次用這個做法要再下載伴奏模型（約 4.5 GB）。生成比較慢，一首歌可能要好幾分鐘。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            #if !arch(arm64)
            Text("這台 Mac 不是 Apple 晶片，會非常慢。").font(.caption).foregroundStyle(.red)
            #endif
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("開始") {
                    StyleCoverWorker.shared.start(library, song, caption: caption.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  tracks: tracks)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(caption.trimmingCharacters(in: .whitespaces).isEmpty || !hasVocals)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
