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
}

/// Songs, the separation queue and where everything lives on disk:
/// ~/Library/Application Support/StemDJ/songs/<id>/{info.json, peaks.json, drums.wav, …}
@MainActor
final class Library: ObservableObject {
    @Published var songs: [Song] = []
    @Published var modelStatus = ""
    @Published var lyricsStatus: [String: String] = [:]   // song id -> what is happening now
    @Published var lyricsEnabled: Bool = UserDefaults.standard.object(forKey: "lyricsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lyricsEnabled, forKey: "lyricsEnabled") }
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

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("StemDJ", isDirectory: true)
        try? FileManager.default.createDirectory(at: songsDir, withIntermediateDirectories: true)
        load()
        // Anything interrupted last time goes back into the queue.
        for i in songs.indices where songs[i].status.isBusy { songs[i].status = .queued }
        for i in songs.indices where songs[i].lyrics == "pending" { songs[i].lyrics = nil }
        runQueue()
        runLyricsQueue()
        backfillBpm()
    }

    var songsDir: URL { root.appendingPathComponent("songs", isDirectory: true) }
    func dir(_ s: Song) -> URL { songsDir.appendingPathComponent(s.id, isDirectory: true) }
    func stemFiles(_ s: Song) -> [URL] { kStemNames.map { dir(s).appendingPathComponent("\($0).wav") } }

    func peaks(_ s: Song) -> [[Float]] {
        guard let d = try? Data(contentsOf: dir(s).appendingPathComponent("peaks.json")) else { return [] }
        return (try? JSONDecoder().decode([[Float]].self, from: d)) ?? []
    }

    // MARK: - songs

    func add(_ urls: [URL]) {
        for url in urls {
            guard let id = Self.fileID(url) else { continue }
            if songs.contains(where: { $0.id == id }) { continue }
            let s = Song(id: id, title: url.deletingPathExtension().lastPathComponent, sourcePath: url.path)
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

    func lyrics(_ s: Song) -> SongLyricsOut? {
        guard let d = try? Data(contentsOf: lyricsURL(s)) else { return nil }
        return try? JSONDecoder().decode(SongLyricsOut.self, from: d)
    }

    func redoLyrics(_ s: Song) {
        try? FileManager.default.removeItem(at: lyricsURL(s))
        update(s.id) { $0.lyrics = nil }
        runLyricsQueue(force: true)
    }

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
            let src = URL(fileURLWithPath: song.sourcePath)
            let out = dir(song)
            let t0 = Date()
            let flags = cancels
            let cancelled: @Sendable () -> Bool = { flags.contains(id) }
            let progress: @Sendable (Double) -> Void = { [weak self] p in
                Task { @MainActor in self?.update(id) { if $0.status.isBusy { $0.status = .separating(p) } } }
            }
            let (duration, peaks, bpm) = try await Task.detached(priority: .userInitiated) {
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
                return (Double(audio.count) / AudioIO.sampleRate, peaks, beats?.bpm)
            }.value
            _ = peaks
            let secs = Date().timeIntervalSince(t0)
            update(id) {
                $0.status = .done
                $0.duration = duration
                $0.separationSeconds = secs
                $0.lyrics = nil
                $0.bpm = bpm
            }
            runLyricsQueue()
        } catch SeparationError.cancelled {
            if songs.contains(where: { $0.id == id }) { update(id) { $0.status = .failed("已取消") } }
        } catch {
            update(id) { $0.status = .failed(error.localizedDescription) }
        }
        cancels.remove(id)
    }

    // MARK: - BPM for songs separated before the tracker existed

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
        let result: String = await Task.detached(priority: .utility) {
            do {
                let vocals = try AudioIO.decode(vocalsURL)
                guard let l = await service.makeLyrics(source: src, vocals: vocals, status: status) else { return "none" }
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
