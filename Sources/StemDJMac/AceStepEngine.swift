import Foundation

/// ACE-Step 1.5 (MIT, ACE Studio / StepFun) for 改風格: the original singer kept, a new band
/// made around them ("complete" with the base model).
/// Runs the official Python code with its MLX path on Apple Silicon, in an environment of
/// its own (separate from Cohere's: different transformers):
///   ~/Library/Application Support/StemDJ/acestep/  src (the code), venv, checkpoints (models)
/// Set up on first use: the code at a pinned commit, `uv sync` from its lockfile (PyTorch,
/// MLX … ≈ 1.2 GB), then the models from Hugging Face (≈ 6 GB without the unused LM, plus the base DiT ≈ 4.5 GB).
enum AceStepEngine {
    /// ACE-Step-1.5 commit the app is tested with.
    static let commit = "ca1e85fe9430179831e6bc6be790c332190a3866"

    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("StemDJ/acestep", isDirectory: true)
    }
    static var src: URL { dir.appendingPathComponent("src", isDirectory: true) }
    static var venv: URL { dir.appendingPathComponent("venv", isDirectory: true) }
    static var python: URL { venv.appendingPathComponent("bin/python") }
    static var checkpoints: URL { dir.appendingPathComponent("checkpoints", isDirectory: true) }
    private static var readyMark: URL { venv.appendingPathComponent(".stemdj-ready-\(commit.prefix(12))") }

    /// The script: inside StemDJ.app, or Resources/ when run with `swift run`.
    static var script: URL? {
        if let u = Bundle.main.url(forResource: "ace_cover", withExtension: "py") { return u }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/ace_cover.py")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    static var isPrepared: Bool { FileManager.default.fileExists(atPath: readyMark.path) }

    private static var uvEnv: [String: String] {
        ["UV_PYTHON_INSTALL_DIR": dir.appendingPathComponent("python").path,
         "UV_CACHE_DIR": dir.appendingPathComponent("uv-cache").path,
         "UV_PROJECT_ENVIRONMENT": venv.path]
    }

    /// The code and its Python environment, made once (and again when `commit` changes).
    static func prepare(status: @escaping @Sendable (String) -> Void) async throws {
        if isPrepared { return }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let uv = try await CohereEngine.uv(status: status)
        status("改風格第一次使用：下載 ACE-Step 程式…")
        let url = URL(string: "https://codeload.github.com/ACE-Step/ACE-Step-1.5/tar.gz/\(commit)")!
        let (tmp, resp) = try await URLSession.shared.download(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw CohereEngine.Failure.step("下載 ACE-Step 失敗") }
        try? fm.removeItem(at: src)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try await CohereEngine.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", tmp.path, "-C", src.path, "--strip-components", "1"])
        try? fm.removeItem(at: tmp)
        status("改風格第一次使用：安裝 PyTorch、MLX 等套件（約 1.2 GB，只要一次）…")
        try await CohereEngine.run(uv, ["sync", "--project", src.path, "--frozen", "--python", "3.12", "--no-dev"], env: uvEnv)
        fm.createFile(atPath: readyMark.path, contents: Data())
    }

    struct Result { var seconds: Double; var device: String; var seed: Int }

    /// Everything the last run printed.
    static var logURL: URL { dir.appendingPathComponent("last.log") }

    private final class LastError: @unchecked Sendable {
        private var value: String?
        private let lock = NSLock()
        func set(_ s: String) { lock.lock(); value = s; lock.unlock() }
        var text: String? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Keeps `vocals` (the song's vocals stem) and has ACE-Step's base model add a new band
    /// in the style `caption` with the instruments `tracks` -> `output` (48 kHz stereo WAV).
    static func complete(vocals: URL, output: URL, caption: String, tracks: [String], lyrics: String?, language: String,
                         bpm: Double?, key: String?,
                         status: @escaping @Sendable (String) -> Void,
                         progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        try await prepare(status: status)
        guard let script else { throw CohereEngine.Failure.step("找不到 ace_cover.py") }
        var spec: [String: Any] = ["src": vocals.path, "out": output.path, "caption": caption, "tracks": tracks,
                                   "lyrics": lyrics ?? "", "language": language, "steps": 32, "seed": -1, "device": "auto"]
        if let bpm { spec["bpm"] = bpm }
        if let key { spec["key"] = key }
        let specURL = output.deletingLastPathComponent().appendingPathComponent("spec-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: spec).write(to: specURL)
        defer { try? FileManager.default.removeItem(at: specURL) }
        status("改風格：載入模型（第一次會從 Hugging Face 下載，要一陣子）…")
        var env = ProcessInfo.processInfo.environment
        env["ACESTEP_CHECKPOINTS_DIR"] = checkpoints.path
        env["HF_HOME"] = dir.appendingPathComponent("hf").path
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        // ACE-Step gives up after 600 s by default; a whole song on the base model can take longer
        env["ACESTEP_GENERATION_TIMEOUT"] = "7200"
        // the whole output goes to last.log (to send when something fails); the error shown is
        // the script's own "S failed: …" line, or the last line that looks like an exception
        FileManager.default.createFile(atPath: logURL.path, contents: Data())
        let log = try? FileHandle(forWritingTo: logURL)
        defer { try? log?.close() }
        let lastError = LastError()
        do {
        try await CohereEngine.run(python, [script.path, specURL.path], env: env, cwd: src) { line in
            log?.write(Data((line + "\n").utf8))
            if line.hasPrefix("S failed: ") { lastError.set(String(line.dropFirst(10))) }
            else if line.range(of: #"^[A-Za-z_.]*(Error|Exception)\b.*:"#, options: .regularExpression) != nil { lastError.set(line) }
            if line.hasPrefix("P "), let p = Double(line.dropFirst(2)) { progress(p) }
            else if line.hasPrefix("S loading base model") { status("改風格：載入伴奏模型（第一次要下載約 4.5 GB）…") }
            else if line.hasPrefix("S Decoding") { status("改風格：輸出音訊…") }
            else if line.hasPrefix("S Preparing inputs") { status("改風格：編伴奏中…") }
        }
        } catch let e as CohereEngine.Failure {
            if let m = lastError.text { throw CohereEngine.Failure.step("\(m)（完整紀錄：\(logURL.path)）") }
            throw e
        }
        let info = (try? Data(contentsOf: URL(fileURLWithPath: output.path + ".json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        try? FileManager.default.removeItem(atPath: output.path + ".json")
        guard FileManager.default.fileExists(atPath: output.path) else { throw CohereEngine.Failure.step("ACE-Step 沒有輸出") }
        return Result(seconds: (info["seconds"] as? NSNumber)?.doubleValue ?? 0,
                      device: info["device"] as? String ?? "",
                      seed: (info["seed"] as? NSNumber)?.intValue ?? -1)
    }
}
