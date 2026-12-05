import CoreML
import CryptoKit
import Foundation
import StemCore
import SwiftUI

/// Songs to stop, readable from the separation thread.
final class CancelSet: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<String>()
    func insert(_ id: String) { lock.lock(); ids.insert(id); lock.unlock() }
    func remove(_ id: String) { lock.lock(); ids.remove(id); lock.unlock() }
    func contains(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
}

enum SongStatus: Codable, Equatable {
    case queued
    case separating(Double)
    case done
    case failed(String)

    var isBusy: Bool { if case .separating = self { return true } else { return false } }
}

struct Song: Identifiable, Codable, Equatable {
    var id: String              // hash of the source file
    var title: String
    var sourcePath: String
    var duration: Double = 0
    var separationSeconds: Double = 0
    var status: SongStatus = .queued
    var addedAt: Date = Date()
    /// nil = not tried, "pending", "aligned" / "lrclib" / "whisper", "none", "failed: …"
    var lyrics: String?
    /// Average tempo from the drums stem; nil = not analysed (yet) or no steady beat.
    var bpm: Double?
    /// nil = not asked for, "want" = in the queue, "pending", "done", "none", "failed: …"
    var chords: String?
    /// Key from the chords ("Am", "Eb"), once chords are done.
    var key: String?
    /// Sent by the karaoke app (only its instrumental + vocals are wanted soon): separated
    /// with less chunk overlap (~1.5x faster) and its two phone files made first.
    var fast: Bool?
    /// The guitar stem split by panning (GuitarSplit): 2 = guitar1.wav / guitar2.wav,
    /// 1 = one guitar or both in the middle (not split), nil = not looked at yet.
    var guitars: Int?
    /// Share of the guitar clearly on its quieter side (what decides the split), 0…0.5.
    var guitarSide: Double?
}

/// A track of the Mac's player and export: the 6 stems, with the guitar as two
/// guitars when the song's guitar stem splits (the phones always get the 6 stems).
struct Track {
    var file: URL
    var label: String
    /// kStemNames index (its colour)
    var stem: Int
    /// guitar 2: drawn a little lighter
    var second = false
}

/// Songs, the separation queue and where everything lives on disk:
/// ~/Library/Application Support/StemDJ/songs/<id>/{info.json, peaks.json, drums.wav, …}
@MainActor
final class Library: ObservableObject {
    @Published var songs: [Song] = []
    @Published var modelStatus = ""
    @Published var lyricsStatus: [String: String] = [:]   // song id -> what is happening now
    @Published var compareStatus: [String: String] = [:]  // song id -> 模型比較 progress
    private var compareWorker: Task<Void, Never>?
    @Published var lyricsEnabled: Bool = UserDefaults.standard.object(forKey: "lyricsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lyricsEnabled, forKey: "lyricsEnabled") }
    }
    @Published var chordsStatus: [String: String] = [:]   // song id -> what is happening now
    /// Chords after separating (the 「抓和弦」 toggle next to 加入歌曲, also in Settings).
    @Published var chordsEnabled: Bool = UserDefaults.standard.object(forKey: "chordsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(chordsEnabled, forKey: "chordsEnabled") }
    }
    @Published var computeUnits: String = UserDefaults.standard.string(forKey: "computeUnits") ?? "all" {
        didSet {
            UserDefaults.standard.set(computeUnits, forKey: "computeUnits")
            separator = nil  // reload with the new setting
        }
    }

    let root: URL
    private var separator: Separator?
    private var worker: Task<Void, Never>?
    private let cancels = CancelSet()
    private let lyricsService = LyricsService()
    private var lyricsWorker: Task<Void, Never>?
    private var picked: [String: LrcHit] = [:]   // song id -> lyrics chosen in the search sheet
    private var chordsWorker: Task<Void, Never>?
    private var chordModel: ChordRecognizer?

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("StemDJ", isDirectory: true)
        try? FileManager.default.createDirectory(at: songsDir, withIntermediateDirectories: true)
        load()
        // Anything interrupted last time goes back into the queue.
        for i in songs.indices where songs[i].status.isBusy { songs[i].status = .queued }
        for i in songs.indices where songs[i].lyrics == "pending" { songs[i].lyrics = nil }
        for i in songs.indices where songs[i].chords == "pending" { songs[i].chords = "want" }
        runQueue()
        runLyricsQueue()
        runChordsQueue()
        backfillBpm()
        backfillGuitars()
    }

    var songsDir: URL { root.appendingPathComponent("songs", isDirectory: true) }
    func dir(_ s: Song) -> URL { songsDir.appendingPathComponent(s.id, isDirectory: true) }
    func stemFiles(_ s: Song) -> [URL] { kStemNames.map { dir(s).appendingPathComponent("\($0).wav") } }
    nonisolated static let guitarIndex = kStemNames.firstIndex(of: "guitar") ?? 4
    func guitarFiles(_ s: Song) -> [URL] { ["guitar1", "guitar2"].map { dir(s).appendingPathComponent("\($0).wav") } }

    /// What the Mac plays and exports: the stems, the guitar as 吉他1 / 吉他2 if split.
    func tracks(_ s: Song) -> [Track] {
        let stems = stemFiles(s)
        let g = guitarFiles(s)
        let split = s.guitars == 2 && g.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        var out: [Track] = []
        for (i, f) in stems.enumerated() {
            if i == Self.guitarIndex && split {
                out.append(Track(file: g[0], label: "吉他1", stem: i))
                out.append(Track(file: g[1], label: "吉他2", stem: i, second: true))
            } else {
                out.append(Track(file: f, label: kStemLabels[i], stem: i))
            }
        }
        return out
    }

    /// Waveforms for tracks(s), then the original mix last.
    func trackPeaks(_ s: Song) -> [[Float]] {
        var p = peaks(s)
        guard p.count > Self.guitarIndex, tracks(s).count > kStemNames.count,
              let d = try? Data(contentsOf: dir(s).appendingPathComponent("peaks_guitars.json")),
              let g = try? JSONDecoder().decode([[Float]].self, from: d), g.count == 2 else { return p }
        p.replaceSubrange(Self.guitarIndex...Self.guitarIndex, with: g)
        return p
    }

    /// Splits a guitar stem into the song's folder (guitar1/2.wav + their waveforms).
    /// Returns 2 if split, 1 if not, and the share on the quieter side. Blocking.
    nonisolated static func splitGuitar(_ guitar: StereoAudio, into folder: URL, force: Bool = false) throws -> (Int, Double) {
        let (r, side) = GuitarSplit.split(guitar, force: force)
        guard let r else { return (1, Double(side)) }
        try AudioIO.writeWav(r.left, to: folder.appendingPathComponent("guitar1.wav"))
        try AudioIO.writeWav(r.right, to: folder.appendingPathComponent("guitar2.wav"))
        try JSONEncoder().encode([AudioIO.peaks(r.left), AudioIO.peaks(r.right)])
            .write(to: folder.appendingPathComponent("peaks_guitars.json"))
        return (2, Double(side))
    }

    /// Songs whose guitar is being split now (the detail view says so).
    @Published var splittingGuitar: Set<String> = []

    /// Splits this song's guitar now (the one on screen goes before the background
    /// backfill); `force`: even if it does not look like two guitars apart.
    func splitGuitarNow(_ s: Song, force: Bool = false) {
        let id = s.id
        guard !splittingGuitar.contains(id), s.status == .done else { return }
        splittingGuitar.insert(id)
        let guitar = stemFiles(s)[Self.guitarIndex], folder = dir(s)
        Task { [weak self] in
            let (n, side): (Int, Double) = await Task.detached(priority: .userInitiated) {
                guard let audio = try? AudioIO.decode(guitar) else { return (1, 0) }
                return (try? Library.splitGuitar(audio, into: folder, force: force)) ?? (1, 0)
            }.value
            self?.splittingGuitar.remove(id)
            self?.update(id) { $0.guitars = n; $0.guitarSide = side }
        }
    }

    /// Opens the song's own folder in Finder with its stems selected (the folder if none yet).
    func revealStems(_ s: Song) {
        let stems = stemFiles(s).filter { FileManager.default.fileExists(atPath: $0.path) }
        if stems.isEmpty { NSWorkspace.shared.open(dir(s)) } else { NSWorkspace.shared.activateFileViewerSelecting(stems) }
    }

    func peaks(_ s: Song) -> [[Float]] {
        guard let d = try? Data(contentsOf: dir(s).appendingPathComponent("peaks.json")) else { return [] }
        return (try? JSONDecoder().decode([[Float]].self, from: d)) ?? []
    }

    // MARK: - songs

    func add(_ urls: [URL], fast: Bool = false) {
        for url in urls {
            guard let id = Self.fileID(url) else { continue }
            if songs.contains(where: { $0.id == id }) { continue }
            let s = Song(id: id, title: url.deletingPathExtension().lastPathComponent, sourcePath: url.path,
                         fast: fast ? true : nil)
            songs.insert(s, at: 0)
            save(s)
        }
        runQueue()
    }

    func remove(_ s: Song) {
        if s.status.isBusy { cancels.insert(s.id) }
        songs.removeAll { $0.id == s.id }
        try? FileManager.default.removeItem(at: dir(s))
    }

    func retry(_ s: Song) {
        update(s.id) { $0.status = .queued }
        runQueue()
    }

    /// Stops a song: taken out of the queue if it is waiting, cancelled if it is separating.
    func cancel(_ s: Song) {
        guard let cur = songs.first(where: { $0.id == s.id }) else { return }
        switch cur.status {
        case .queued: update(s.id) { $0.status = .failed("已取消") }
        case .separating: cancels.insert(s.id)
        default: break
        }
    }

    /// Stops the song being separated and empties the queue.
    func cancelAll() {
        for s in songs where s.status == .queued || s.status.isBusy { cancel(s) }
    }

    var hasWork: Bool { songs.contains { $0.status == .queued || $0.status.isBusy } }

    func lyricsURL(_ s: Song) -> URL { dir(s).appendingPathComponent("lyrics.json") }

    // MARK: - 模型比較 (each model transcribes on its own; scored afterwards against the lyrics)

    /// What one model heard of the song, on its own (no lyrics looked up, no language hint).
    struct CompareResult: Codable {
        var model: String          // LyricsModel raw value
        var seconds: Double        // listening time
        var heard: [LyricsService.HeardLine]
    }

    /// A line start marked by ear: line index and text in the reference lyrics, ms in this recording.
    /// A line start in this recording: marked by ear with ⏎, or (site = true) the lyrics
    /// site's LRC time, when that LRC fits this recording.
    struct TruthMark: Codable, Hashable { var i: Int; var text: String; var ms: Int; var site: Bool? = nil }

    private func compareDir(_ s: Song) -> URL { dir(s).appendingPathComponent("compare", isDirectory: true) }
    private func truthURL(_ s: Song) -> URL { dir(s).appendingPathComponent("truth.json") }

    func compareResults(_ s: Song) -> [LyricsModel: CompareResult] {
        var out: [LyricsModel: CompareResult] = [:]
        for m in LyricsModel.allCases {
            let u = compareDir(s).appendingPathComponent("\(m.rawValue).json")
            if let d = try? Data(contentsOf: u), let r = try? JSONDecoder().decode(CompareResult.self, from: d) { out[m] = r }
        }
        return out
    }

    func truth(_ s: Song) -> [TruthMark] {
        guard let d = try? Data(contentsOf: truthURL(s)) else { return [] }
        return (try? JSONDecoder().decode([TruthMark].self, from: d)) ?? []
    }

    func saveTruth(_ s: Song, _ marks: [TruthMark]) {
        if marks.isEmpty { try? FileManager.default.removeItem(at: truthURL(s)); return }
        try? JSONEncoder().encode(marks.sorted { $0.ms < $1.ms }).write(to: truthURL(s))
    }

    /// Runs [models] one after another on the song's vocals, each transcribing on its own;
    /// results go to compare/<model>.json (the song's lyrics are not touched).
    func compareModels(_ s: Song, _ models: [LyricsModel]) {
        guard compareWorker == nil, s.status == .done else { return }
        let id = s.id
        let vocalsURL = stemFiles(s)[kStemNames.firstIndex(of: "vocals") ?? 3]
        let outDir = compareDir(s)
        compareWorker = Task { [weak self] in
            let service = LyricsService()  // its own models: the lyrics queue may run meanwhile
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let decode = Task.detached(priority: .utility) { try AudioIO.decode(vocalsURL) }
            guard let vocals = try? await decode.value else {
                self?.compareStatus[id] = nil
                self?.compareWorker = nil
                return
            }
            for (k, m) in models.enumerated() {
                let head = "\(k + 1)/\(models.count) \(m.label)"
                self?.compareStatus[id] = head + "…"
                let status: @Sendable (String) -> Void = { msg in
                    Task { @MainActor in self?.compareStatus[id] = "\(head)：\(msg)" }
                }
                let result = await Task.detached(priority: .utility) { () -> CompareResult? in
                    guard let heard = try? await service.transcribeOnly(vocals, model: m, status: status) else { return nil }
                    return CompareResult(model: m.rawValue, seconds: service.lastListenSeconds,
                                         heard: heard.map { LyricsService.HeardLine(text: $0.text, words: $0.words) })
                }.value
                if let r = result, let d = try? JSONEncoder().encode(r) {
                    try? d.write(to: outDir.appendingPathComponent("\(m.rawValue).json"))
                }
                if Task.isCancelled { break }
            }
            self?.compareStatus[id] = nil
            self?.compareWorker = nil
        }
    }

    func stopCompare() {
        compareWorker?.cancel()
    }

    /// 用這個: the song's lyrics from what this model heard: the reference lyrics timed by
    /// it, or (no reference) its own transcript.
    func useCompareResult(_ s: Song, _ r: CompareResult, reference: SongLyricsOut?) -> SongLyricsOut {
        let heard = r.heard.map { (text: $0.text, words: $0.words) }
        let label = (LyricsModel(rawValue: r.model)?.label ?? r.model) + "，聽 \(Int(r.seconds)) 秒"
        var out: SongLyricsOut
        if let ref = reference, !ref.lines.isEmpty {
            let a = LyricsAligner.align(lines: ref.lines.map(\.text), lrcTimes: ref.lines.map(\.t), heard: heard.flatMap(\.words))
            out = SongLyricsOut(source: "aligned", trackName: ref.trackName, artistName: ref.artistName, matched: a.matched, lines: a.lines)
        } else {
            out = SongLyricsOut(source: "whisper", trackName: s.title, artistName: "", lines: LyricsAligner.linesFromWhisper(heard))
        }
        out.model = label
        saveLyrics(s, out)
        update(s.id) { $0.lyrics = out.source }
        return out
    }

    func lyrics(_ s: Song) -> SongLyricsOut? {
        guard let d = try? Data(contentsOf: lyricsURL(s)) else { return nil }
        return try? JSONDecoder().decode(SongLyricsOut.self, from: d)
    }

    /// Lyrics with the timing fixed by hand (offset, marks); the phones get them too.
    func saveLyrics(_ s: Song, _ l: SongLyricsOut) {
        guard let d = try? JSONEncoder().encode(l) else { return }
        try? d.write(to: lyricsURL(s), options: .atomic)
    }

    func chordsURL(_ s: Song) -> URL { dir(s).appendingPathComponent("chords.json") }

    /// Beat grid from the drums (beats.json), for the chord chart's bars.
    func beats(_ s: Song) -> BeatInfo? {
        guard let d = try? Data(contentsOf: dir(s).appendingPathComponent("beats.json")) else { return nil }
        return try? JSONDecoder().decode(BeatInfo.self, from: d)
    }

    func chords(_ s: Song) -> SongChords? {
        guard let d = try? Data(contentsOf: chordsURL(s)) else { return nil }
        return try? JSONDecoder().decode(SongChords.self, from: d)
    }

    /// 抓和弦 / 重抓和弦 for a separated song.
    func redoChords(_ s: Song) {
        guard songs.first(where: { $0.id == s.id })?.status == .done else { return }
        update(s.id) { $0.chords = "want" }
        runChordsQueue()
    }

    func redoLyrics(_ s: Song) {
        try? FileManager.default.removeItem(at: lyricsURL(s))
        update(s.id) { $0.lyrics = nil }
        runLyricsQueue(force: true)
    }

    /// Lyrics picked by hand (search): timed against what Whisper already heard.
    func pickLyrics(_ s: Song, _ hit: LrcHit) {
        picked[s.id] = hit
        redoLyrics(s)
    }

    /// LRCLIB search for the search sheet: by title / artist, or by a line that was
    /// sung (Genius finds the song, LRCLIB has the lyrics).
    func searchLyrics(title: String, artist: String, line: String, duration: Double) async -> [LrcHit] {
        var hits: [LrcHit] = []
        if !line.isEmpty {
            hits = await lyricsService.searchByLine(line)
        } else if !title.isEmpty {
            hits = await LrcLib.search(title: title, artist: artist)
            if hits.isEmpty, !artist.isEmpty { hits = await LrcLib.search(q: "\(artist) \(title)") }
            if hits.isEmpty { hits = await LrcLib.search(q: title) }
        }
        var seen = Set<Int>()
        return LrcLib.rank(hits.filter { seen.insert($0.id).inserted }, duration: duration)
    }

    /// Title / artist from the file name (what the search sheet starts with).
    func fileTags(_ s: Song) -> SongTags { tagsFromFileName(URL(fileURLWithPath: s.sourcePath), duration: s.duration) }

    private func update(_ id: String, _ f: (inout Song) -> Void) {
        guard let i = songs.firstIndex(where: { $0.id == id }) else { return }
        f(&songs[i])
        save(songs[i])
    }

    // MARK: - queue

    private func runQueue() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, let next = self.songs.last(where: { $0.status == .queued }) {
                await self.process(next)
            }
            self?.worker = nil
        }
    }

    private func process(_ song: Song) async {
        let id = song.id
        guard songs.first(where: { $0.id == id })?.status == .queued else { return }
        cancels.remove(id)
        update(id) { $0.status = .separating(0) }
        do {
            let sep = try await loadSeparator()
            // Karaoke jobs: chunks overlap 25 % instead of 50 % (2/3 of the chunks; the
            // 1.3 s crossfades still hide the seams).
            let fast = song.fast == true
            sep.overlap = fast ? 0.25 : 0.5
            let src = URL(fileURLWithPath: song.sourcePath)
            let out = dir(song)
            let t0 = Date()
            let flags = cancels
            let cancelled: @Sendable () -> Bool = { flags.contains(id) }
            let progress: @Sendable (Double) -> Void = { [weak self] p in
                Task { @MainActor in self?.update(id) { if $0.status.isBusy { $0.status = .separating(p) } } }
            }
            let (duration, peaks, bpm, guitars) = try await Task.detached(priority: .userInitiated) {
                let audio = try AudioIO.decode(src)
                let stems = try sep.separate(audio, progress: progress, isCancelled: cancelled)
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                for (i, s) in stems.enumerated() {
                    try AudioIO.writeWav(s, to: out.appendingPathComponent("\(kStemNames[i]).wav"))
                }
                var peaks = stems.map { AudioIO.peaks($0) }
                peaks.append(AudioIO.peaks(audio))  // last = original mix
                try JSONEncoder().encode(peaks).write(to: out.appendingPathComponent("peaks.json"))
                // Tempo from the drums (same tracker as the phone's SYNC).
                let beats = Beats.track(stems[kStemNames.firstIndex(of: "drums") ?? 0])
                if let beats { try? JSONEncoder().encode(beats).write(to: out.appendingPathComponent("beats.json")) }
                // Two guitars panned apart: 吉他1 / 吉他2 (a few seconds; the Mac only).
                for old in ["guitar1.wav", "guitar2.wav", "peaks_guitars.json"] {
                    try? FileManager.default.removeItem(at: out.appendingPathComponent(old))
                }
                let guitars = stems.count > Library.guitarIndex
                    ? ((try? Library.splitGuitar(stems[Library.guitarIndex], into: out)) ?? (1, 0)) : (1, 0)
                return (Double(audio.count) / AudioIO.sampleRate, peaks, beats?.bpm, guitars)
            }.value
            _ = peaks
            let secs = Date().timeIntervalSince(t0)
            update(id) {
                $0.status = .done
                $0.duration = duration
                $0.separationSeconds = secs
                $0.lyrics = nil
                $0.bpm = bpm
                $0.guitars = guitars.0
                $0.guitarSide = guitars.1
                if self.chordsEnabled { $0.chords = "want" }
            }
            runLyricsQueue()
            runChordsQueue()
            // The phones' AAC copies now, in the background: their downloads then start at once.
            let stems = stemFiles(song)
            Task.detached(priority: .utility) { PhoneFiles.prepare(stems: stems, dir: out, karaokeFirst: fast) }
        } catch SeparationError.cancelled {
            if songs.contains(where: { $0.id == id }) { update(id) { $0.status = .failed("已取消") } }
        } catch {
            update(id) { $0.status = .failed(error.localizedDescription) }
        }
        cancels.remove(id)
    }

    // MARK: - BPM for songs separated before the tracker existed

    /// Songs separated before the guitar split: split their guitar stems, one at a time.
    private func backfillGuitars() {
        let todo = songs.filter { $0.status == .done && $0.guitars == nil }
            .map { ($0.id, stemFiles($0)[Self.guitarIndex], dir($0)) }
        guard !todo.isEmpty else { return }
        Task { [weak self] in
            for (id, guitar, folder) in todo {
                // Done meanwhile (opened on screen)?
                guard let self, self.songs.first(where: { $0.id == id })?.guitars == nil,
                      !self.splittingGuitar.contains(id) else { continue }
                self.splittingGuitar.insert(id)
                let (n, side): (Int, Double) = await Task.detached(priority: .background) {
                    guard let audio = try? AudioIO.decode(guitar) else { return (1, 0) }
                    return (try? Library.splitGuitar(audio, into: folder)) ?? (1, 0)
                }.value
                self.splittingGuitar.remove(id)
                self.update(id) { $0.guitars = n; $0.guitarSide = side }
            }
        }
    }

    private func backfillBpm() {
        let todo = songs.filter { $0.status == .done && $0.bpm == nil
            && !FileManager.default.fileExists(atPath: dir($0).appendingPathComponent("beats.json").path) }
        guard !todo.isEmpty else { return }
        let jobs = todo.map { ($0.id, stemFiles($0)[kStemNames.firstIndex(of: "drums") ?? 0], dir($0)) }
        // Runs on the main actor; only the analysis goes to a background thread.
        Task { [weak self] in
            for (id, drums, folder) in jobs {
                let bpm: Double? = await Task.detached(priority: .background) {
                    guard let audio = try? AudioIO.decode(drums), let beats = Beats.track(audio) else { return nil }
                    try? JSONEncoder().encode(beats).write(to: folder.appendingPathComponent("beats.json"))
                    return beats.bpm
                }.value
                if let bpm { self?.update(id) { $0.bpm = bpm } }
            }
        }
    }

    // MARK: - lyrics (after separation, one song at a time, never blocks separating)

    private func runLyricsQueue(force: Bool = false) {
        guard lyricsWorker == nil, lyricsEnabled || force else { return }
        lyricsWorker = Task { [weak self] in
            while let self, let next = self.songs.last(where: { $0.status == .done && $0.lyrics == nil }) {
                await self.makeLyrics(next)
                if !self.lyricsEnabled && !force { break }
            }
            self?.lyricsWorker = nil
        }
    }

    private func makeLyrics(_ song: Song) async {
        let id = song.id
        update(id) { $0.lyrics = "pending" }
        let vocalsURL = stemFiles(song)[kStemNames.firstIndex(of: "vocals") ?? 3]
        let src = URL(fileURLWithPath: song.sourcePath)
        let out = lyricsURL(song)
        let status: @Sendable (String) -> Void = { [weak self] m in
            Task { @MainActor in self?.lyricsStatus[id] = m }
        }
        let service = lyricsService
        let choice = picked.removeValue(forKey: id)
        let heardCache = dir(song).appendingPathComponent("heard.json")
        let result: String = await Task.detached(priority: .utility) {
            do {
                let vocals = try AudioIO.decode(vocalsURL)
                guard var l = await service.makeLyrics(source: src, vocals: vocals, picked: choice, heardCache: heardCache,
                                                       status: status) else { return "none" }
                if let m = service.lastModel { l.model = m }  // which recognizer, how long (to compare)
                let enc = JSONEncoder()
                enc.outputFormatting = [.withoutEscapingSlashes]
                try enc.encode(l).write(to: out)
                return l.source
            } catch {
                return "failed: \(error.localizedDescription)"
            }
        }.value
        lyricsStatus[id] = nil
        if songs.contains(where: { $0.id == id }) { update(id) { $0.lyrics = result } }
    }

    // MARK: - chords (after separation, one song at a time; a few seconds each)

    private func runChordsQueue() {
        guard chordsWorker == nil else { return }
        chordsWorker = Task { [weak self] in
            while let self, let next = self.songs.last(where: { $0.status == .done && $0.chords == "want" }) {
                await self.makeChords(next)
            }
            self?.chordsWorker = nil
        }
    }

    private func makeChords(_ song: Song) async {
        let id = song.id
        update(id) { $0.chords = "pending" }
        chordsStatus[id] = "抓和弦中…"
        do {
            let model = try await loadChordModel()
            // The harmony without vocals and drums: bass, other, guitar, piano.
            let files = ["bass", "other", "guitar", "piano"].compactMap { n in
                kStemNames.firstIndex(of: n).map { stemFiles(song)[$0] }
            }
            let folder = dir(song)
            let out = chordsURL(song)
            let vocalsFile = stemFiles(song)[kStemNames.firstIndex(of: "vocals") ?? 3]
            let result: SongChords = try await Task.detached(priority: .utility) {
                var mix: StereoAudio?
                for f in files where FileManager.default.fileExists(atPath: f.path) {
                    let a = try AudioIO.decode(f)
                    if var m = mix {
                        let n = min(m.count, a.count)
                        for i in 0..<n { m.left[i] += a.left[i]; m.right[i] += a.right[i] }
                        mix = m
                    } else {
                        mix = a
                    }
                }
                guard let mix else { throw SeparationError.badModel("找不到分好的軌") }
                let grid = (try? Data(contentsOf: folder.appendingPathComponent("beats.json")))
                    .flatMap { try? JSONDecoder().decode(BeatInfo.self, from: $0) }
                var r = try model.recognize(mix, beats: grid?.beats, downbeat: grid?.downbeat ?? 0)
                // where there is singing (intros / interludes / outros in the chart)
                if FileManager.default.fileExists(atPath: vocalsFile.path), let v = try? AudioIO.decode(vocalsFile) {
                    r.vocalHop = 0.1
                    r.vocal = ChordRecognizer.vocalActivity(v, hop: 0.1)
                }
                let enc = JSONEncoder()
                enc.outputFormatting = [.withoutEscapingSlashes]
                try enc.encode(r).write(to: out)
                return r
            }.value
            let any = result.chords.contains { $0.root >= 0 }
            if songs.contains(where: { $0.id == id }) {
                update(id) { $0.chords = any ? "done" : "none"; $0.key = result.key?.name }
            }
        } catch {
            if songs.contains(where: { $0.id == id }) { update(id) { $0.chords = "failed: \(error.localizedDescription)" } }
        }
        chordsStatus[id] = nil
    }

    private func loadChordModel() async throws -> ChordRecognizer {
        if let m = chordModel { return m }
        guard let pkg = Self.chordModelPackage() else { throw SeparationError.badModel("找不到 ChordModel.mlpackage") }
        let cache = root.appendingPathComponent("model", isDirectory: true)
        let m = try await Task.detached(priority: .userInitiated) { () throws -> ChordRecognizer in
            try ChordRecognizer(modelURL: try Separator.compiledModel(pkg, cacheDir: cache))
        }.value
        chordModel = m
        return m
    }

    /// Bundled chord model (StemDJ.app/Contents/Resources) or Resources/ChordModel.mlpackage in the source tree.
    static func chordModelPackage() -> URL? {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["STEMDJ_CHORD_MODEL"] { candidates.append(URL(fileURLWithPath: env)) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("ChordModel.mlpackage")) }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/ChordModel.mlpackage"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func loadSeparator() async throws -> Separator {
        if let s = separator { return s }
        guard let pkg = Self.modelPackage() else {
            throw SeparationError.badModel("找不到 StemModel.mlpackage")
        }
        modelStatus = "第一次使用：正在為這台 Mac 編譯模型（約 1 分鐘）…"
        let units: MLComputeUnits = computeUnits == "gpu" ? .cpuAndGPU : computeUnits == "cpu" ? .cpuOnly : .all
        let cache = root.appendingPathComponent("model", isDirectory: true)
        let s = try await Task.detached(priority: .userInitiated) { () throws -> Separator in
            let meta = try JSONDecoder().decode(ModelMeta.self, from: Data(contentsOf: pkg.deletingPathExtension().appendingPathExtension("json")))
            let compiled = try Separator.compiledModel(pkg, cacheDir: cache)
            return try Separator(modelURL: compiled, meta: meta, computeUnits: units)
        }.value
        modelStatus = ""
        separator = s
        return s
    }

    /// Bundled model (StemDJ.app/Contents/Resources) or, when run from the
    /// source tree, Models/StemModel.mlpackage / $STEMDJ_MODEL.
    static func modelPackage() -> URL? {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["STEMDJ_MODEL"] { candidates.append(URL(fileURLWithPath: env)) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("StemModel.mlpackage")) }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Models/StemModel.mlpackage"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - persistence

    private func load() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: songsDir, includingPropertiesForKeys: nil)) ?? []
        songs = dirs.compactMap { d in
            guard let data = try? Data(contentsOf: d.appendingPathComponent("info.json")) else { return nil }
            return try? JSONDecoder().decode(Song.self, from: data)
        }.sorted { $0.addedAt > $1.addedAt }
    }

    private func save(_ s: Song) {
        let d = dir(s)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? JSONEncoder().encode(s).write(to: d.appendingPathComponent("info.json"))
    }

    /// SHA-256 of the first 1 MB + size: same song file -> same entry.
    static func fileID(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 1 << 20)) ?? Data()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        var hasher = SHA256()
        hasher.update(data: head)
        hasher.update(data: withUnsafeBytes(of: size) { Data($0) })
        return hasher.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}
