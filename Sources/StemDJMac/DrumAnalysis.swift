import Combine
import CryptoKit
import Darwin
import Foundation
import StemCore

/// A single serial queue avoids simultaneous environment installs and keeps
/// the comparison's CPU timings from competing with each other.
@MainActor
final class DrumAnalysisWorker: ObservableObject {
    static let shared = DrumAnalysisWorker()
    @Published private(set) var runningSong: String?
    @Published private(set) var runningEngine: DrumAnalysisEngine?
    @Published private(set) var status: [String: String] = [:]
    @Published private(set) var results: [String: DrumAnalysisResult] = [:]
    @Published private(set) var folders: [String: URL] = [:]
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var waiting: [DrumAnalysisEngine] = []
    @Published private(set) var comparisons: [String: DrumComparison] = [:]
    private var task: Task<Void, Never>?

    func key(_ song: Song, _ engine: DrumAnalysisEngine) -> String { song.id + ":" + engine.rawValue }
    func result(_ song: Song, _ engine: DrumAnalysisEngine) -> DrumAnalysisResult? { results[key(song, engine)] }
    func folder(_ song: Song, _ engine: DrumAnalysisEngine) -> URL? { folders[key(song, engine)] }

    func analyze(_ song: Song, directory: URL, engines: [DrumAnalysisEngine], cacheOnly: Bool = false) {
        guard runningSong == nil else { return }
        runningSong = song.id
        waiting = cacheOnly ? [] : engines
        for engine in waiting {
            status[key(song, engine)] = "等待前一個模型完成"
            progress[key(song, engine)] = nil
        }
        task = Task { [self] in
            defer {
                for engine in waiting { status[key(song, engine)] = "已停止，尚未執行" }
                waiting = []; runningSong = nil; runningEngine = nil; task = nil
            }
            for engine in engines {
                if Task.isCancelled { break }
                waiting.removeAll { $0 == engine }
                runningEngine = engine
                let k = key(song, engine)
                defer { refreshComparison(song) }
                status[k] = "檢查鼓軌與快取…"
                do {
                    let output = try await DrumAnalyzer.analyze(directory: directory, engine: engine, cacheOnly: cacheOnly, progress: { [weak self] fraction in
                        Task { @MainActor in self?.progress[k] = fraction }
                    }) { [weak self] text in
                        Task { @MainActor in self?.status[k] = text }
                    }
                    try Task.checkCancellation()
                    for other in DrumAnalysisEngine.allCases {
                        let otherKey = key(song, other)
                        if let old = results[otherKey], old.sourceSHA256 != output.result.sourceSHA256 {
                            results[otherKey] = nil; folders[otherKey] = nil
                            status[otherKey] = "鼓軌已變更，請重新分析"
                        }
                    }
                    results[k] = output.result
                    folders[k] = output.folder
                    status[k] = output.result.reusedStems == true && !output.cached
                        ? "完成 · 已更新鼓點（沿用分軌）" : "完成 · \(output.cached ? "使用快取" : "新分析")"
                    progress[k] = nil
                } catch is DrumAnalyzer.CacheMiss {
                    results[k] = nil; folders[k] = nil; status[k] = "尚未分析"
                } catch is CancellationError {
                    progress[k] = nil
                    status[k] = "已停止，可重新分析"
                    break
                } catch {
                    progress[k] = nil
                    if cacheOnly { results[k] = nil; folders[k] = nil }
                    status[k] = "失敗：\(error.localizedDescription)"
                    // One failed model does not discard the other model's result.
                }
            }
        }
    }

    func cancel() { task?.cancel() }

    private func refreshComparison(_ song: Song) {
        // Compute once when analysis changes, not on every gameplay frame.
        guard let a = result(song, .mdx23c), let b = result(song, .larsnet),
              a.sourceSHA256 == b.sourceSHA256, a.version == b.version else {
            comparisons[song.id] = nil
            return
        }
        comparisons[song.id] = DrumComparison(a.notes, b.notes)
    }
}

enum DrumAnalyzer {
    static let mdxRevision = "1afae58e3c64ba86c3ec20c44826a142fc889e8f"
    static let larsRevision = "17d631fd18e77ee2f1d23ee7b3fc0fb46ae629e2"
    static let pipeline = "5"
    static var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StemDJ/drum-models", isDirectory: true)
    }
    static var python: URL { home.appendingPathComponent("venv/bin/python") }
    static var script: URL? {
        if let bundled = Bundle.main.url(forResource: "drum_analyze", withExtension: "py") { return bundled }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/drum_analyze.py")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    struct Output { let result: DrumAnalysisResult; let folder: URL; let cached: Bool }
    struct CacheMiss: Error {}

    static func analyze(directory: URL, engine: DrumAnalysisEngine, cacheOnly: Bool = false,
                        progress: @escaping @Sendable (Double) -> Void = { _ in },
                        status: @escaping @Sendable (String) -> Void) async throws -> Output {
        let source = directory.appendingPathComponent("drums.wav")
        let hash = try await Task.detached(priority: .utility) {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            var digest = SHA256()
            while let block = try file.read(upToCount: 1_048_576), !block.isEmpty { digest.update(data: block) }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
        try Task.checkCancellation()
        let revision = engine == .mdx23c ? mdxRevision : larsRevision
        let folder = directory.appendingPathComponent("drum-game/\(engine.rawValue)-v\(pipeline)-\(revision.prefix(8))-\(hash)")
        let json = folder.appendingPathComponent("result.json")
        if let data = try? Data(contentsOf: json), let result = try? JSONDecoder().decode(DrumAnalysisResult.self, from: data),
           valid(result, engine: engine, revision: revision, hash: hash, folder: folder) {
            return Output(result: result, folder: folder, cached: true)
        }
        // Prefer the newest reusable audio and preserve both prior charts.
        let previous = reusableCache(directory: directory, engine: engine, revision: revision, hash: hash)
        let legacy = previous?.result
        let legacyFolder = previous?.folder
        let reusable = previous != nil
        if cacheOnly && !reusable { throw CacheMiss() }
        if cacheOnly && !FileManager.default.isExecutableFile(atPath: python.path), let legacy, let legacyFolder {
            return Output(result: legacy, folder: legacyFolder, cached: true)
        }
        // An invalid/incomplete cache is not a successful analysis.
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        guard let script else { throw CohereEngine.Failure.step("找不到 drum_analyze.py") }
        if !reusable || !FileManager.default.isExecutableFile(atPath: python.path) {
            try await prepare(status: status)
        }
        let spec = home.appendingPathComponent("job-\(UUID().uuidString).json")
        let log = directory.appendingPathComponent("drum-game/\(engine.rawValue)\(reusable ? "-onsets" : "")-last.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var settings: [String: Any] = ["engine": engine.rawValue, "input": source.path,
            "output": folder.path, "home": home.path, "sourceSHA256": hash]
        if let legacyFolder { settings["reuseDirectory"] = legacyFolder.path }
        try JSONSerialization.data(withJSONObject: settings).write(to: spec, options: .atomic)
        defer { try? FileManager.default.removeItem(at: spec) }
        do {
            try await DrumProcess.run(python, ["-u", script.path, spec.path], log: log,
                                      env: ["PYTHONUNBUFFERED": "1"]) { line in
                if line.hasPrefix("S ") { status(String(line.dropFirst(2))) }
                else if let p = separationProgress(line) {
                    progress(p)
                    status("\(engine.label)：分離中 \(Int(p * 100))%")
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw CohereEngine.Failure.step("\(error.localizedDescription)\n紀錄：\(log.path)") }
        let result = try JSONDecoder().decode(DrumAnalysisResult.self, from: Data(contentsOf: json))
        guard valid(result, engine: engine, revision: revision, hash: hash, folder: folder) else {
            throw CohereEngine.Failure.step("模型結果不完整，請重新分析")
        }
        return Output(result: result, folder: folder, cached: false)
    }

    static func reusableCache(directory: URL, engine: DrumAnalysisEngine, revision: String, hash: String)
        -> (result: DrumAnalysisResult, folder: URL)? {
        for version in [4, 3, 2, 1] {
            let folder = directory.appendingPathComponent("drum-game/\(engine.rawValue)-v\(version)-\(revision.prefix(8))-\(hash)")
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("result.json")),
                  let result = try? JSONDecoder().decode(DrumAnalysisResult.self, from: data),
                  valid(result, engine: engine, revision: revision, hash: hash, folder: folder, version: version) else { continue }
            return (result, folder)
        }
        return nil
    }

    /// Accept both the structured Python protocol and the pinned MDX tqdm
    /// output, which arrives as carriage-return-delimited stderr lines.
    static func separationProgress(_ line: String) -> Double? {
        let value: Double?
        if line.hasPrefix("P ") {
            value = Double(line.dropFirst(2).trimmingCharacters(in: .whitespaces))
        } else if line.hasPrefix("Separating:"), let end = line.firstIndex(of: "%"),
                  let token = line[..<end].split(whereSeparator: { $0.isWhitespace }).last,
                  let percent = Double(token) {
            value = percent / 100
        } else { return nil }
        guard let value, value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    static func valid(_ result: DrumAnalysisResult, engine: DrumAnalysisEngine,
                              revision: String, hash: String, folder: URL, version: Int = 5) -> Bool {
        let names: Set<String> = engine == .mdx23c ? ["kick", "snare", "toms", "hh", "ride", "crash"] : ["kick", "snare", "toms", "hihat", "cymbals"]
        return result.version == version && result.engine == engine && result.revision == revision && result.sourceSHA256 == hash
            && result.duration.isFinite && result.duration > 0 && result.seconds.isFinite && result.seconds >= 0
            && Set(result.stems.map(\.name)) == names && result.stems.count == names.count
            && result.stems.allSatisfy { $0.file == $0.name + ".wav" && FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) }
            && result.notes.allSatisfy { $0.time.isFinite && $0.time >= 0 && $0.time < result.duration && $0.velocity.isFinite && (0...1).contains($0.velocity) }
    }

    private static func prepare(status: @escaping @Sendable (String) -> Void) async throws {
        let mark = home.appendingPathComponent("venv/.ready-\(mdxRevision)-torch26-v1")
        if FileManager.default.fileExists(atPath: mark.path), FileManager.default.isExecutableFile(atPath: python.path) { return }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let uv = try await CohereEngine.uv(status: status)
        let env = ["UV_CACHE_DIR": home.appendingPathComponent("uv-cache").path,
                   "UV_PYTHON_INSTALL_DIR": home.appendingPathComponent("python").path]
        status("首次使用：建立鼓模型專用 Python 環境…")
        try await DrumProcess.run(uv, ["venv", "--python", "3.11", "--allow-existing", home.appendingPathComponent("venv").path], env: env)
        status("首次使用：安裝 PyTorch 與兩個鼓模型的相依套件…")
        try await DrumProcess.run(uv, ["pip", "install", "--python", python.path,
            "torch==2.6.0", "torchaudio==2.6.0", "numpy==1.26.4", "soundfile==0.13.1",
            "scipy==1.15.2", "librosa==0.11.0", "pyyaml==6.0.2", "gdown==5.2.0", "tqdm==4.67.1",
            "mdxnet-infer @ https://github.com/openmirlab/mdxnet-infer/archive/\(mdxRevision).zip"], env: env)
        try Task.checkCancellation()
        try Data().write(to: mark, options: .atomic)
    }
}

/// Drain stdout completely, preserve split UTF-8/lines, and synchronise process
/// startup with cancellation so closing a sheet cannot leave inference running.
enum DrumProcess {
    private final class Control: @unchecked Sendable {
        let lock = NSLock()
        var cancelled = false
        let process = Process()
        func start() throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw CancellationError() }
            try process.run()
        }
        func cancel() {
            lock.lock(); cancelled = true
            if process.isRunning { process.terminate() }
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
                lock.lock(); defer { lock.unlock() }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    static func run(_ exe: URL, _ args: [String], log: URL? = nil, env: [String: String] = [:],
                    line: (@Sendable (String) -> Void)? = nil) async throws {
        let control = Control(), pipe = Pipe()
        let p = control.process
        p.executableURL = exe; p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        p.standardOutput = pipe; p.standardError = pipe
        do {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    defer {
                        if p.isRunning { control.cancel() }
                        try? pipe.fileHandleForReading.close()
                        try? pipe.fileHandleForWriting.close()
                    }
                    do {
                        if let log { try Data().write(to: log) }
                        let file = try log.map { try FileHandle(forWritingTo: $0) }
                        defer { try? file?.close() }
                        try control.start()
                        // Close the parent's duplicate writer so EOF is observable.
                        try? pipe.fileHandleForWriting.close()
                        var pending = Data(), tail: [String] = []
                        func emit(_ data: Data) {
                            let text = String(decoding: data, as: UTF8.self)
                            tail.append(text); if tail.count > 8 { tail.removeFirst() }
                            line?(text)
                        }
                        // Return as soon as bytes arrive; filling a fixed-size
                        // read can conceal progress until much later.
                        while true {
                            let data = pipe.fileHandleForReading.availableData
                            if data.isEmpty { break }
                            try file?.write(contentsOf: data)
                            pending.append(data)
                            while let index = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                                emit(Data(pending[..<index])); pending.removeSubrange(...index)
                            }
                        }
                        if !pending.isEmpty { emit(pending) }
                        p.waitUntilExit()
                        if p.terminationStatus != 0 {
                            throw CohereEngine.Failure.step("\(exe.lastPathComponent) 結束碼 \(p.terminationStatus)：\n" + tail.filter { !$0.isEmpty }.joined(separator: "\n"))
                        }
                        continuation.resume()
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { control.cancel() }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
    }
}
