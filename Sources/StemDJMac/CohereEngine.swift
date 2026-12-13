import Foundation
import StemCore

/// Cohere Transcribe 2 (2B), to try it against SenseVoice and Whisper
/// in 模型比較. There is no Swift / Core ML / sherpa-onnx build of the 2.0 models that
/// keeps their word timestamps yet, so this runs the official transformers code in a
/// Python environment of its own (Resources/cohere_transcribe.py):
///   ~/Library/Application Support/StemDJ/cohere/  uv, venv (Python 3.12), hf (models)
/// Set up on first use (uv downloads Python; PyTorch + transformers ≈ 1 GB; the models
/// comes from Hugging Face, ≈ 4 GB). Nano was tried too and dropped: it heard a
/// Japanese song as English throughout.
enum CohereEngine {
    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("StemDJ/cohere", isDirectory: true)
    }
    static var python: URL { dir.appendingPathComponent("venv/bin/python") }
    private static var readyMark: URL { dir.appendingPathComponent("venv/.stemdj-ready-1") }

    /// The script: inside StemDJ.app, or Resources/ when run with `swift run`.
    static var script: URL? {
        if let u = Bundle.main.url(forResource: "cohere_transcribe", withExtension: "py") { return u }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/cohere_transcribe.py")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    enum Failure: LocalizedError {
        case step(String)
        var errorDescription: String? { if case .step(let s) = self { return s }; return nil }
    }

    // MARK: - setup

    /// uv: one already installed, or its official standalone build (MIT / Apache-2.0).
    static func uv(status: @escaping @Sendable (String) -> Void) async throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for p in ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv",
                  dir.appendingPathComponent("uv/uv").path] where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        status("第一次使用：下載 uv（Python 管理工具）…")
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let url = URL(string: "https://github.com/astral-sh/uv/releases/latest/download/uv-\(triple).tar.gz")!
        let (tmp, resp) = try await URLSession.shared.download(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.step("下載 uv 失敗") }
        let to = dir.appendingPathComponent("uv")
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        try await run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", tmp.path, "-C", to.path, "--strip-components", "1"])
        try? FileManager.default.removeItem(at: tmp)
        let bin = to.appendingPathComponent("uv")
        guard FileManager.default.isExecutableFile(atPath: bin.path) else { throw Failure.step("解開 uv 失敗") }
        return bin
    }

    /// The Python environment, made once.
    static func prepare(status: @escaping @Sendable (String) -> Void) async throws {
        if FileManager.default.fileExists(atPath: readyMark.path) { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let uv = try await uv(status: status)
        let venv = dir.appendingPathComponent("venv")
        status("Cohere 第一次使用：建立 Python 3.12 環境…")
        try await run(uv, ["venv", "--python", "3.12", "--allow-existing", venv.path], env: uvEnv)
        status("Cohere 第一次使用：安裝 PyTorch 與 transformers（約 1 GB，只要一次）…")
        // The 2.0 models are on transformers' main branch (not in a release yet).
        try await run(uv, ["pip", "install", "--python", python.path,
                           "transformers[torch,audio] @ https://github.com/huggingface/transformers/archive/refs/heads/main.zip",
                           "soundfile", "numpy"], env: uvEnv)
        FileManager.default.createFile(atPath: readyMark.path, contents: Data())
    }

    private static var uvEnv: [String: String] {
        ["UV_PYTHON_INSTALL_DIR": dir.appendingPathComponent("python").path,
         "UV_CACHE_DIR": dir.appendingPathComponent("uv-cache").path]
    }

    // MARK: - transcribe

    /// 16 kHz mono -> lines with word times, and the seconds spent listening (model loading
    /// not counted). `language`: one of the 14, or nil (detected).
    static func transcribe(_ audio: [Float], modelId: String, label: String, language: String?,
                           status: @escaping @Sendable (String) -> Void) async throws -> (lines: [(text: String, words: [HeardWord])], seconds: Double) {
        try await prepare(status: status)
        guard let script else { throw Failure.step("找不到 cohere_transcribe.py") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let wav = work.appendingPathComponent("in.wav")
        let outFile = work.appendingPathComponent("out.json")
        try writeWav(audio, to: wav)
        let langs: Set<String> = ["en", "fr", "de", "it", "es", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar"]
        let lang = language.flatMap { langs.contains($0) ? $0 : nil } ?? "auto"
        status("聽寫人聲軌（\(label)）：載入模型（第一次會從 Hugging Face 下載）…")
        var env = ProcessInfo.processInfo.environment
        env["HF_HOME"] = dir.appendingPathComponent("hf").path
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        try await run(python, [script.path, wav.path, outFile.path, modelId, lang], env: env) { line in
            if line.hasPrefix("P "), let p = Double(line.dropFirst(2)) {
                status("聽寫人聲軌（\(label)）\(Int(p * 100))%")
            } else if line.hasPrefix("S align failed") {
                status("聽寫人聲軌（\(label)）：這段沒有字的時間，平均分配")
            }
        }
        guard let d = try? Data(contentsOf: outFile),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let lines = o["lines"] as? [[String: Any]] else { throw Failure.step("\(label) 沒有輸出結果") }
        let seconds = (o["seconds"] as? NSNumber)?.doubleValue ?? 0
        let out: [(text: String, words: [HeardWord])] = lines.compactMap { l in
            let words = (l["words"] as? [[String: Any]] ?? []).compactMap { w -> HeardWord? in
                guard let t = w["text"] as? String, let s = (w["start"] as? NSNumber)?.doubleValue,
                      let e = (w["end"] as? NSNumber)?.doubleValue else { return nil }
                return HeardWord(text: t, start: s, end: e)
            }
            let text = (l["text"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            return text.isEmpty || words.isEmpty ? nil : (text, words)
        }
        return (out, seconds)
    }

    /// 16-bit PCM WAV, 16 kHz mono.
    private static func writeWav(_ pcm: [Float], to url: URL) throws {
        var d = Data(capacity: 44 + pcm.count * 2)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count * 2))
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count * 2))
        for v in pcm {
            let s = Int16(max(-32767, min(32767, Int((v * 32767).rounded()))))
            withUnsafeBytes(of: s.littleEndian) { d.append(contentsOf: $0) }
        }
        try d.write(to: url)
    }

    // MARK: - processes

    /// Runs a program; stdout lines go to `line`; a failure carries the end of its output.
    static func run(_ exe: URL, _ args: [String], env: [String: String]? = nil, cwd: URL? = nil,
                    line: (@Sendable (String) -> Void)? = nil) async throws {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        if let env {
            var e = ProcessInfo.processInfo.environment
            for (k, v) in env { e[k] = v }
            p.environment = e
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let log = LogTail()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            for l in s.split(whereSeparator: \.isNewline) {
                log.add(String(l))
                line?(String(l))
            }
        }
        // 停止 (模型比較) cancels the task: stop the process with it.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                p.terminationHandler = { _ in c.resume() }
                do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
        try Task.checkCancellation()
        pipe.fileHandleForReading.readabilityHandler = nil
        guard p.terminationStatus == 0 else {
            throw Failure.step("\(exe.lastPathComponent) 失敗（\(p.terminationStatus)）：\(log.text)")
        }
    }

    /// The last few lines a process printed (for the error message).
    private final class LogTail: @unchecked Sendable {
        private var lines: [String] = []
        private let lock = NSLock()
        func add(_ l: String) { lock.lock(); lines.append(l); if lines.count > 6 { lines.removeFirst() }; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: " / ") }
    }
}
