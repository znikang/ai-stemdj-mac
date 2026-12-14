import Foundation

/// ACE-Step 1.5 (MIT, ACE Studio / StepFun) for 改風格: the song re-made in another style
/// ("cover": melody, chords and structure from the song, the sound from a description).
/// Runs the official Python code with its MLX path on Apple Silicon, in an environment of
/// its own (separate from Cohere's: different transformers):
///   ~/Library/Application Support/StemDJ/acestep/  src (the code), venv, checkpoints (models)
/// Set up on first use: the code at a pinned commit, `uv sync` from its lockfile (PyTorch,
/// MLX … ≈ 1.2 GB), then the models from Hugging Face (≈ 6 GB without the unused LM).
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

    /// `input` (any sample rate) -> `output` (48 kHz stereo WAV) in the style `caption`.
    /// `strength` 0…1: how closely it keeps the song. `lyrics` nil = instrumental.
    static func cover(input: URL, output: URL, caption: String, strength: Double, lyrics: String?, language: String, vocalsOnly: Bool,
                      status: @escaping @Sendable (String) -> Void,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        try await prepare(status: status)
        guard let script else { throw CohereEngine.Failure.step("找不到 ace_cover.py") }
        var lyricsArg = "-"
        if let lyrics, !lyrics.isEmpty {
            let f = output.deletingLastPathComponent().appendingPathComponent("lyrics-\(UUID().uuidString).txt")
            try lyrics.write(to: f, atomically: true, encoding: .utf8)
            lyricsArg = f.path
        }
        defer { if lyricsArg != "-" { try? FileManager.default.removeItem(atPath: lyricsArg) } }
        status("改風格：載入模型（第一次會從 Hugging Face 下載，要一陣子）…")
        var env = ProcessInfo.processInfo.environment
        env["ACESTEP_CHECKPOINTS_DIR"] = checkpoints.path
        env["HF_HOME"] = dir.appendingPathComponent("hf").path
        env["ACESTEP_LM_BACKEND"] = "mlx"
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        try await CohereEngine.run(python, [script.path, input.path, output.path, caption, String(strength), lyricsArg, language,
                                            "auto", "-1", vocalsOnly ? "vocals" : "mix"],
                                   env: env, cwd: src) { line in
            if line.hasPrefix("P "), let p = Double(line.dropFirst(2)) { progress(p) }
            else if line.hasPrefix("S Decoding") { status("改風格：輸出音訊…") }
            else if line.hasPrefix("S Preparing inputs") { status("改風格：讀歌、生成中…") }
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
