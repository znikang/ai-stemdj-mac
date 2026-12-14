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

    static let presets: [(label: String, caption: String)] = [
        ("爵士", "smooth jazz, upright bass, brushed drums, piano trio, warm"),
        ("Lo-fi", "lo-fi hip hop, mellow, vinyl crackle, soft drums, chill"),
        ("Bossa nova", "bossa nova, nylon guitar, soft percussion, relaxed"),
        ("搖滾", "rock, distorted electric guitars, powerful drums, energetic"),
        ("EDM", "EDM, festival, big synth leads, four on the floor, energetic"),
        ("鋼琴獨奏", "solo piano, emotional, expressive, acoustic grand piano"),
        ("弦樂", "orchestral, string ensemble, cinematic, lush"),
        ("8-bit", "8-bit chiptune, retro video game, square waves"),
        ("R&B", "contemporary R&B, smooth groove, warm bass, soulful"),
        ("民謠", "acoustic folk, fingerpicked guitar, intimate"),
        ("木吉他", "acoustic guitar only, unplugged, fingerstyle, no drums, no electric guitar, no bass"),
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

    /// `fullMix`: give ACE-Step the whole song (closest, but its instruments leak through and
    /// the style words lose) or just the vocals (melody and words only, the caption decides the band).
    func start(_ library: Library, _ s: Song, caption: String, strength: Double, sing: Bool, fullMix: Bool) {
        guard running == nil else { return }
        let id = s.id
        running = id
        status[id] = "準備中…"
        progress[id] = 0
        let stems = library.stemFiles(s)
        let vocalsIndex = kStemNames.firstIndex(of: "vocals") ?? 3
        let lyrics = sing ? Self.lyrics(library, s) : nil
        let outDir = folder(library, s)
        task = Task { [weak self] in
            let report: @Sendable (String) -> Void = { m in Task { @MainActor in self?.status[id] = m } }
            let prog: @Sendable (Double) -> Void = { p in Task { @MainActor in self?.progress[id] = p } }
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: work) }
                // the song from its stems (no original is kept): all of them, or no vocals for an instrumental
                let input = work.appendingPathComponent("in.wav")
                try await Task.detached(priority: .userInitiated) {
                    var left: [Float] = [], right: [Float] = []
                    for (i, f) in stems.enumerated() where FileManager.default.fileExists(atPath: f.path) {
                        if fullMix ? (!sing && i == vocalsIndex) : i != vocalsIndex { continue }
                        let a = try AudioIO.decode(f)
                        if left.isEmpty { left = a.left; right = a.right; continue }
                        let n = min(left.count, a.count)
                        for k in 0..<n { left[k] += a.left[k]; right[k] += a.right[k] }
                    }
                    guard !left.isEmpty else { throw CohereEngine.Failure.step("找不到分好的軌") }
                    try AudioIO.writeWav(StereoAudio(left: left, right: right), to: input)
                }.value
                let wav = work.appendingPathComponent("out.wav")
                let r = try await AceStepEngine.cover(input: input, output: wav, caption: caption, strength: strength,
                                                      lyrics: lyrics?.text, language: lyrics?.language ?? "unknown", vocalsOnly: !fullMix,
                                                      status: report, progress: prog)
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
                    list.append(StyleCover(id: cid, style: caption, strength: strength, sung: lyrics != nil, fullMix: fullMix,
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
                    Text(s).font(.caption).foregroundStyle(s.hasPrefix("失敗") ? .red : .secondary).lineLimit(2)
                    Spacer()
                    if worker.busy && !s.hasPrefix("失敗") { Button("停止") { worker.cancel() }.controlSize(.small) }
                    else if s.hasPrefix("失敗") { Button("關掉") { worker.status[song.id] = nil }.controlSize(.small) }
                }
            }
            if list.isEmpty && worker.status[song.id] == nil {
                Text("用 AI 把這首歌改成別的風格（旋律、和弦照原曲，編曲和音色換掉）。產生的是新的錄音，原唱的聲音不會保留。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(list) { c in
                HStack(spacing: 8) {
                    Button { toggle(c) } label: {
                        Image(systemName: playing == c.id ? "pause.fill" : "play.fill").frame(width: 20)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.style).lineLimit(1)
                        Text("貼近原曲 \(Int(c.strength * 100))% · \(c.fullMix == true ? "參考整首" : "參考人聲") · \(c.sung ? "唱歌詞" : "純演奏") · 生成 \(formatTime(c.seconds))")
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

/// Pick the style and how close to stay to the song.
private struct StyleCoverSheet: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @AppStorage("coverStyle") private var caption = StyleCoverWorker.presets[0].caption
    @AppStorage("coverStrength2") private var strength = 0.7
    @AppStorage("coverSing") private var sing = true
    @AppStorage("coverFullMix") private var fullMix = false

    var body: some View {
        let lyrics = StyleCoverWorker.lyrics(library, song)
        VStack(alignment: .leading, spacing: 14) {
            Text("改風格：\(song.title)").font(.title3.bold())
            Text("風格").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 6) {
                ForEach(StyleCoverWorker.presets, id: \.label) { p in
                    Button(p.label) { caption = p.caption }
                        .buttonStyle(.bordered)
                        .tint(caption == p.caption ? .accentColor : nil)
                }
            }
            TextField("用英文描述想要的風格，例如：bossa nova, nylon guitar, soft female vocals", text: $caption, axis: .vertical)
                .lineLimit(2...4)
            Text("英文描述效果最好：曲風、樂器、人聲、氣氛。不要的也寫出來，例如 acoustic guitar only, no drums, no electric guitar。").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("貼近原曲")
                    Slider(value: $strength, in: 0.2...1.0, step: 0.05)
                    Text("\(Int(strength * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                Text("高：旋律、和弦、段落都照原曲（太高會跟原曲很像、風格變化小）；低：比較自由，主要是風格。建議從 70% 開始試。").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Picker("參考原曲的", selection: $fullMix) {
                    Text("只有人聲（建議）").tag(false)
                    Text("整首").tag(true)
                }
                .pickerStyle(.segmented)
                Text(fullMix ? "整首：最像原曲，但原本的樂器（鼓、電吉他）會留下來，風格描述比較沒用。"
                             : "只有人聲：只拿旋律和歌詞，伴奏完全照風格描述重做。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("唱歌詞（用這首抓到的歌詞）", isOn: $sing).disabled(lyrics == nil)
            Text(lyrics == nil ? "這首沒有歌詞，會做成純演奏。" : "關掉就做成純演奏（不含人聲）。")
                .font(.caption).foregroundStyle(.secondary)
            if !AceStepEngine.isPrepared {
                Text("第一次使用要下載 Python 套件（約 1.2 GB）和模型（約 6 GB），要等一段時間；之後就不用。")
                    .font(.caption).foregroundStyle(.orange)
            }
            #if !arch(arm64)
            Text("這台 Mac 不是 Apple 晶片，會非常慢。").font(.caption).foregroundStyle(.red)
            #endif
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("開始") {
                    StyleCoverWorker.shared.start(library, song, caption: caption.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  strength: strength, sing: sing && lyrics != nil, fullMix: fullMix)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(caption.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
