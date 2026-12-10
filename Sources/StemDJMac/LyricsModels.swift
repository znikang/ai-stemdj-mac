import CSherpaOnnx
import Foundation
import StemCore

/// What 對歌詞時間 listens with (設定 → 歌詞辨識模型), to compare on real songs:
/// SenseVoice-Small (default) or WhisperKit large-v3-turbo (large-v3, small and base were
/// dropped: worse and/or much slower in every 模型比較 run). SenseVoice (sherpa-onnx) does one
/// pass per chunk instead of token by token, much faster; zh / en / ja / ko / yue only).
enum LyricsModel: String, CaseIterable, Identifiable {
    case senseVoice, whisperTurbo, cohere2, cohereNano
    var id: String { rawValue }

    var label: String {
        switch self {
        case .whisperTurbo: return "Whisper large-v3-turbo"
        case .senseVoice: return "SenseVoice small"
        case .cohere2: return "Cohere Transcribe 2"
        case .cohereNano: return "Cohere Transcribe 2 Nano"
        }
    }

    var note: String {
        switch self {
        case .whisperTurbo: return "什麼語言都聽得懂；中英日韓粵以外的歌用這個（約 630 MB）"
        case .senseVoice: return "中英日韓粵，非常快；其他語言聽不懂（約 240 MB）"
        case .cohere2: return "測試中：2B，14 種語言（中日韓英等，沒有粵語）；第一次要裝 Python 環境（約 1 GB）和模型（約 4 GB）"
        case .cohereNano: return "測試中：450M，14 種語言，比 2B 快很多；第一次要裝 Python 環境（約 1 GB）和模型（約 1 GB）"
        }
    }

    /// The Hugging Face model it runs (CohereEngine), for the Cohere ones.
    var cohereModelId: String? {
        switch self {
        case .cohere2: return "CohereLabs/cohere-transcribe-2.0"
        case .cohereNano: return "CohereLabs/cohere-transcribe-2.0-nano"
        default: return nil
        }
    }

    /// The folder in argmaxinc/whisperkit-coreml (matched as "*<name>/*").
    var whisperKitName: String? {
        switch self {
        case .whisperTurbo: return "openai_whisper-large-v3-v20240930_turbo_632MB"
        case .senseVoice, .cohere2, .cohereNano: return nil
        }
    }

    /// Frees the disk of models no longer offered (large-v3 / small / base, about 1.3 GB),
    /// and forgets a setting that pointed at one of them.
    static func removeDropped() {
        let d = UserDefaults.standard
        if let v = d.string(forKey: "lyricsModel"), LyricsModel(rawValue: v) == nil { d.removeObject(forKey: "lyricsModel") }
        let key = "droppedWhisperLargeSmallBase"
        guard !d.bool(forKey: key) else { return }
        d.set(true, forKey: key)
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let repo = docs.appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml")
        for name in ["openai_whisper-large-v3_947MB", "openai_whisper-small_216MB", "openai_whisper-base"] {
            try? fm.removeItem(at: repo.appendingPathComponent(name))
        }
    }

    static var current: LyricsModel {
        LyricsModel(rawValue: UserDefaults.standard.string(forKey: "lyricsModel") ?? "") ?? .senseVoice
    }
}

/// SenseVoice-Small through sherpa-onnx's C API (CSherpaOnnx, Package.swift).
final class SenseVoiceEngine: @unchecked Sendable {
    static let archive = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/" +
        "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2")!

    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("StemDJ/models/sensevoice", isDirectory: true)
    }
    static var modelFile: URL { dir.appendingPathComponent("model.int8.onnx") }
    static var tokensFile: URL { dir.appendingPathComponent("tokens.txt") }
    static var ready: Bool {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: modelFile.path)[.size] as? Int) ?? 0
        return size > 100_000_000 && fm.fileExists(atPath: tokensFile.path)
    }

    /// The official archive (~160 MB): only the model and its tokens are kept.
    static func download(status: @escaping @Sendable (String) -> Void) async throws {
        status("第一次使用：下載 SenseVoice 模型（約 160 MB）…")
        let (tmp, response) = try await URLSession.shared.download(from: archive)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work); try? FileManager.default.removeItem(at: tmp) }
        status("解開 SenseVoice 模型…")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xjf", tmp.path, "-C", work.path]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fm = FileManager.default
        guard let e = fm.enumerator(at: work, includingPropertiesForKeys: nil) else { throw CocoaError(.fileNoSuchFile) }
        // allObjects: iterating the enumerator itself isn't allowed in async code (Swift 6).
        let found = e.allObjects.compactMap { $0 as? URL }
        for url in found where url.lastPathComponent == "model.int8.onnx" || url.lastPathComponent == "tokens.txt" {
            let to = dir.appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: to)
            try fm.moveItem(at: url, to: to)
        }
        guard ready else { throw CocoaError(.fileReadCorruptFile) }
    }

    private let recognizer: OpaquePointer

    /// `language`: zh / en / ja / ko / yue, or "auto" (detected per chunk).
    init(threads: Int = 4, language: String = "auto") throws {
        // C strings for the config (freed once the recognizer has copied them).
        var owned: [UnsafeMutablePointer<CChar>] = []
        func c(_ s: String) -> UnsafePointer<CChar> {
            let p = strdup(s)!
            owned.append(p)
            return UnsafePointer(p)
        }
        defer { owned.forEach { free($0) } }
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16000
        config.feat_config.feature_dim = 80
        config.model_config.tokens = c(Self.tokensFile.path)
        config.model_config.num_threads = Int32(threads)
        config.model_config.debug = 0
        config.model_config.provider = c("cpu")
        config.model_config.sense_voice.model = c(Self.modelFile.path)
        config.model_config.sense_voice.language = c(language)
        config.model_config.sense_voice.use_itn = 0
        config.decoding_method = c("greedy_search")
        guard let r = SherpaOnnxCreateOfflineRecognizer(&config) else { throw CocoaError(.featureUnsupported) }
        recognizer = r
    }

    deinit { SherpaOnnxDestroyOfflineRecognizer(recognizer) }

    /// 16 kHz mono -> what was sung, with a time per token (the same shape Whisper gives).
    /// The language: the one it was made with ("auto": detected per chunk).
    func transcribe(_ audio: [Float], progress: (Double) -> Void) -> [(text: String, words: [HeardWord])] {
        var tokens: [(text: String, start: Double)] = []
        let parts = Self.chunks(audio, maxSec: 25)
        for (i, (s, e)) in parts.enumerated() {
            progress(Double(i) / Double(max(1, parts.count)))
            guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { continue }
            audio.withUnsafeBufferPointer { buf in
                SherpaOnnxAcceptWaveformOffline(stream, 16000, buf.baseAddress! + s, Int32(e - s))
            }
            SherpaOnnxDecodeOfflineStream(recognizer, stream)
            if let r = SherpaOnnxGetOfflineStreamResult(stream) {
                let n = Int(r.pointee.count)
                if n > 0, let arr = r.pointee.tokens_arr, let ts = r.pointee.timestamps {
                    for k in 0..<n {
                        guard let t = arr[k] else { continue }
                        let text = String(cString: t)
                        if text.hasPrefix("<|") { continue }  // <|zh|>, <|NEUTRAL|>, ...
                        tokens.append((text, Double(s) / 16000 + Double(ts[k])))
                    }
                }
                SherpaOnnxDestroyOfflineRecognizerResult(r)
            }
            SherpaOnnxDestroyOfflineStream(stream)
        }
        progress(1)
        // Lines: a stretch of singing (split at gaps over a second). SentencePiece's
        // word start (U+2581) becomes a leading space, as in Whisper's words.
        var out: [(text: String, words: [HeardWord])] = []
        var i = 0
        while i < tokens.count {
            var j = i + 1
            while j < tokens.count, tokens[j].start - tokens[j - 1].start <= 1.0 { j += 1 }
            var words: [HeardWord] = []
            for k in i..<j {
                let w = tokens[k].text.replacingOccurrences(of: "\u{2581}", with: " ")
                let end = k + 1 < j ? min(tokens[k + 1].start, tokens[k].start + 0.5) : tokens[k].start + 0.3
                let clean = w.trimmingCharacters(in: .whitespaces)
                if !clean.isEmpty { words.append(HeardWord(text: clean, start: tokens[k].start, end: end)) }
            }
            let text = tokens[i..<j].map { $0.text.replacingOccurrences(of: "\u{2581}", with: " ") }.joined()
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty, !words.isEmpty { out.append((text, words)) }
            i = j
        }
        return out
    }

    /// Chunks of at most maxSec, each ending at the quietest 200 ms in its last third;
    /// silent chunks skipped. -> [start, end) sample pairs. (As sensevoice.cpp on the phones.)
    static func chunks(_ pcm: [Float], maxSec: Double) -> [(Int, Int)] {
        let hop = 1600
        let nb = pcm.count / hop + 1
        var rms = [Float](repeating: 0, count: nb)
        for b in 0..<nb {
            let s = b * hop, e = min(pcm.count, s + hop)
            guard e > s else { continue }
            var acc: Float = 0
            for k in s..<e { acc += pcm[k] * pcm[k] }
            rms[b] = (acc / Float(e - s)).squareRoot()
        }
        let sorted = rms.sorted()
        let loud = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
        let silent = max(loud * 0.05, 1e-4)
        let maxB = Int(maxSec * 10)
        var out: [(Int, Int)] = []
        var start = 0
        while start < nb {
            var end = min(nb, start + maxB)
            if end < nb {
                var best = end
                var bestLevel = Float.greatestFiniteMagnitude
                var b = start + maxB * 2 / 3
                while b + 2 <= end {
                    let l = rms[b] + rms[b + 1]
                    if l < bestLevel { bestLevel = l; best = b + 1 }
                    b += 1
                }
                end = best
            }
            if rms[start..<end].contains(where: { $0 > silent }) { out.append((start * hop, min(pcm.count, end * hop))) }
            start = end
        }
        return out
    }
}
