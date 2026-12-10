import Foundation
import StemCore
import WhisperKit

/// Lyrics for a separated song, with per-word timing for karaoke:
///   1. tags / file name -> LRCLIB (text, and line timing when it has it)
///   2. Whisper on the separated vocals -> what is sung, with word timestamps
///   3. LRCLIB text aligned to what was heard ("aligned"); a live or edited
///      version lines up because the timing comes from this recording
///   4. no title known or LRCLIB has nothing: search Genius with heard lines
///      (Genius matches lyric text; LRCLIB only searches titles), take title and
///      artist from it, get the lyrics from LRCLIB and check them against what
///      was heard
///   5. still nothing: the recognised text itself ("whisper")
final class LyricsService: @unchecked Sendable {
    /// The recognizer: 設定 → 歌詞辨識模型 (LyricsModel), SenseVoice by default.
    private var whisper: WhisperKit?
    private var whisperName: String?
    private var senseVoice: SenseVoiceEngine?
    private var senseVoiceLanguage = ""
    /// Which model the last makeLyrics listened with and for how long (SongLyricsOut.model).
    private(set) var lastModel: String?
    private(set) var lastListenSeconds: Double = 0
    private var modelOverride: LyricsModel?

    /// What Whisper heard, kept in the song folder so picking other lyrics by hand
    /// only re-times them (no second transcription).
    struct HeardLine: Codable { var text: String; var words: [HeardWord] }

    /// `picked`: lyrics chosen by hand (search) instead of looking them up.
    /// `model`: listen with this one instead of 設定's (模型比較).
    func makeLyrics(source: URL, vocals: StereoAudio, picked: LrcHit? = nil, heardCache: URL? = nil,
                    model: LyricsModel? = nil,
                    status: @escaping @Sendable (String) -> Void) async -> SongLyricsOut? {
        modelOverride = model
        defer { modelOverride = nil }
        var tags = await readSongTags(source)
        tags.duration = Double(vocals.count) / AudioIO.sampleRate
        var fileTags = tagsFromFileName(source, duration: tags.duration)
        fileTags.duration = tags.duration
        var hit = picked
        var hits: [LrcHit] = []
        var note: String?
        if picked == nil {
            // The file's tags and its name can disagree (romanised tags, "Track 01", a
            // name written by hand): ask with both, keep what was found.
            status("找歌詞（LRCLIB）…")
            var asked: [String] = []
            for t in [tags, fileTags] {
                let q = [t.artist, t.title].filter { !$0.isEmpty }.joined(separator: " ")
                guard !t.title.isEmpty, !asked.contains(q) else { continue }
                asked.append(q)
                if let h = await LrcLib.find(t), !hits.contains(where: { $0.id == h.id }) { hits.append(h) }
            }
            hit = hits.first
            if hits.isEmpty { note = "LRCLIB 查不到「\(asked.joined(separator: "」「"))」" }
        }

        var heard: [(text: String, words: [HeardWord])] = []
        lastModel = nil
        lastListenSeconds = 0
        if picked != nil, let c = heardCache, let d = try? Data(contentsOf: c),
           let cached = try? JSONDecoder().decode([HeardLine].self, from: d) {
            heard = cached.map { (text: $0.text, words: $0.words) }
        } else {
            do {
                heard = try await transcribe(vocals, language: hit.map { Self.language(of: lyricsText($0)) } ?? nil, status: status)
                if let c = heardCache {
                    try? JSONEncoder().encode(heard.map { HeardLine(text: $0.text, words: $0.words) }).write(to: c)
                }
            } catch {
                status("聽寫失敗：\(error.localizedDescription)")
            }
        }
        let heardText = heard.map(\.text).joined(separator: " ")

        // Two candidates (tags / file name): the one whose words were sung.
        if hits.count > 1, !heard.isEmpty {
            hit = hits.max { LyricsAligner.similarity(lyricsText($0), heardText) < LyricsAligner.similarity(lyricsText($1), heardText) }
        }
        // A hit whose words were never sung is the wrong song (or a bad tag guess).
        if picked == nil, let h = hit, !heard.isEmpty, LyricsAligner.similarity(lyricsText(h), heardText) < 0.2 {
            note = "LRCLIB 的「\(h.artistName) \(h.trackName)」和唱的對不上"
            hit = nil
        }
        if hit == nil, !heard.isEmpty {
            status("用聽到的歌詞反查歌名…")
            hit = await reverseLookup(heard: heard, heardText: heardText, duration: tags.duration)
            if hit == nil { note = (note ?? "LRCLIB 查不到") + "，反查也沒找到" }
        }

        if let h = hit {
            let synced = h.synced.map(parseLRC) ?? []
            let lines = synced.isEmpty
                ? (h.plain ?? "").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                : synced.map(\.1)
            let times = synced.isEmpty ? nil : synced.map(\.0)
            // English among Japanese (...) lyrics: heard again in English; both go to the
            // aligner, each word in the lyrics takes whichever has it.
            var english: [(text: String, words: [HeardWord])] = []
            if !heard.isEmpty, Self.hasEnglish(lines) {
                let cache = heardCache.map { URL(fileURLWithPath: $0.path + ".en") }
                if let c = cache, let d = try? Data(contentsOf: c),
                   let cached = try? JSONDecoder().decode([HeardLine].self, from: d) {
                    english = cached.map { (text: $0.text, words: $0.words) }
                } else {
                    status("歌詞有英文：再用英文聽一次…")
                    english = (try? await transcribe(vocals, language: "en", status: status)) ?? []
                    if let c = cache, !english.isEmpty {
                        try? JSONEncoder().encode(english.map { HeardLine(text: $0.text, words: $0.words) }).write(to: c)
                    }
                }
            }
            let extra = english.flatMap(\.words)
            // LRCLIB only has a shorter version (radio edit...): the rest from what was heard.
            let short = Self.isShortVersion(h, lrcTimes: times, songDuration: tags.duration, heard: heard)
            let shortNote = short ? "網路上只有短版歌詞（\(h.trackName)），後面用聽到的補上" : nil
            if !heard.isEmpty {
                let r = LyricsAligner.align(lines: lines, lrcTimes: times, heard: heard.flatMap(\.words), extraHeard: extra)
                // With LRC line times a weak match falls back to them; plain LRCLIB text
                // (no times) is still the right text, so keep it unless almost nothing matched.
                // With LRC times a line starts at its LRC time plus the offset the heard lines
                // agree on, so a sparse match (a voice the recognizer hears little of) still
                // beats the bare LRC times — which are off for a different recording.
                if r.matched >= (times != nil ? 0.15 : 0.3) || (times == nil && (r.matched >= 0.1 || picked != nil)) {
                    let out = short ? LyricsAligner.fillUncovered(r.lines, lines: lines, heard: heard, extraHeard: extra) : r.lines
                    return SongLyricsOut(source: "aligned", trackName: h.trackName, artistName: h.artistName, matched: r.matched,
                                         lines: out, note: shortNote)
                }
                note = "LRCLIB 的歌詞幾乎對不上唱的（\(Int(r.matched * 100))%）"
            }
            if let times {
                var out = zip(times, lines).map { LyricLineOut(t: $0.0, text: $0.1) }
                if short, let last = times.last {
                    out = LyricsAligner.fillUncovered(out, lines: lines, heard: heard, extraHeard: extra,
                                                      coveredUntil: Double(last) / 1000 + 5)
                }
                return SongLyricsOut(source: "lrclib", trackName: h.trackName, artistName: h.artistName,
                                     lines: out, note: note ?? shortNote)
            }
        }
        guard !heard.isEmpty else { return nil }
        return SongLyricsOut(source: "whisper", trackName: tags.title, artistName: tags.artist,
                             lines: LyricsAligner.linesFromWhisper(heard), note: note)
    }

    /// 模型比較: [model] alone on the vocals: no lyrics looked up, no language hint.
    func transcribeOnly(_ vocals: StereoAudio, model: LyricsModel,
                        status: @escaping @Sendable (String) -> Void) async throws -> [(text: String, words: [HeardWord])] {
        modelOverride = model
        defer { modelOverride = nil }
        lastListenSeconds = 0
        return try await transcribe(vocals, language: nil, status: status)
    }

    // MARK: - songs mixing languages, short versions

    /// Lyrics mainly in another language with English in them (whole lines or words
    /// inside lines: "Like a bird in a cage それって楽しい？"). Forced to Japanese the
    /// English comes out as katakana and matches nothing, so it is heard again in English.
    static func hasEnglish(_ lines: [String]) -> Bool {
        let text = lines.joined(separator: " ")
        guard let main = language(of: text), main != "en" else { return false }
        let words = text.split(whereSeparator: { !($0.isASCII && $0.isLetter) }).filter { $0.count >= 2 }
        return words.count >= 6
    }

    /// LRCLIB has a shorter version than this recording (a radio edit, TV size): its
    /// length (or its last line) well before the end of what was sung.
    static func isShortVersion(_ h: LrcHit, lrcTimes: [Int]?, songDuration: Double,
                               heard: [(text: String, words: [HeardWord])]) -> Bool {
        let lastSung = heard.last?.words.last?.end ?? 0
        if h.duration > 0 { return songDuration - h.duration > 25 && lastSung > h.duration + 15 }
        if let last = lrcTimes?.last { return lastSung - Double(last) / 1000 > 40 }
        return false
    }

    // MARK: - Whisper

    /// Main language of a lyrics text: kana -> ja, hangul -> ko, han -> zh, else en.
    /// nil when there is nothing to go by (Whisper then detects it).
    static func language(of text: String) -> String? {
        var kana = 0, hangul = 0, han = 0, latin = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF: kana += 1
            case 0xAC00...0xD7AF: hangul += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: han += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        let cjk = kana + hangul + han
        if cjk == 0 { return latin > 0 ? "en" : nil }
        if kana * 10 >= cjk { return "ja" }   // Japanese mixes in lots of kanji
        if hangul > han { return "ko" }
        return cjk * 3 >= latin ? "zh" : "en"
    }

    private func transcribe(_ vocals: StereoAudio, language: String?, status: @escaping @Sendable (String) -> Void) async throws -> [(text: String, words: [HeardWord])] {
        let model = modelOverride ?? LyricsModel.current
        let audio = try AudioIO.monoResampled(vocals, to: 16_000)
        // Listening time only (not the first download / Core ML compile of a model).
        var t0 = Date()
        defer {
            lastListenSeconds += Date().timeIntervalSince(t0)  // both passes of a mixed-language song
            lastModel = "\(model.label)，聽 \(Int(lastListenSeconds)) 秒"
        }
        if let id = model.cohereModelId {
            let r = try await CohereEngine.transcribe(audio, modelId: id, label: model.label, language: language, status: status)
            t0 = Date(timeIntervalSinceNow: -r.seconds)   // listening only, not loading the model
            return r.lines
        }
        guard let name = model.whisperKitName else {
            // SenseVoice
            if !SenseVoiceEngine.ready { try await SenseVoiceEngine.download(status: status) }
            // The lyrics' language (as on the phones); none known: SenseVoice detects it.
            let lang = language.flatMap { ["zh", "en", "ja", "ko", "yue"].contains($0) ? $0 : nil } ?? "auto"
            if senseVoice == nil || senseVoiceLanguage != lang {
                senseVoice = nil
                senseVoice = try SenseVoiceEngine(language: lang)
                senseVoiceLanguage = lang
            }
            guard let sv = senseVoice else { return [] }
            t0 = Date()
            status("聽寫人聲軌（\(model.label)）…")
            return sv.transcribe(audio) { p in status("聽寫人聲軌（\(model.label)）\(Int(p * 100))%") }
        }
        if whisper == nil || whisperName != name {
            status("第一次使用 \(model.label)：下載並準備模型…")
            whisper = nil
            whisper = try await WhisperKit(WhisperKitConfig(model: name))
            whisperName = name
        }
        guard let whisper else { return [] }
        t0 = Date()
        status("聽寫人聲軌（\(model.label)）…")
        let options = DecodingOptions(language: language, detectLanguage: language == nil,
                                      wordTimestamps: true, chunkingStrategy: .vad)
        let results = try await whisper.transcribe(audioArray: audio, decodeOptions: options)
        let special = try NSRegularExpression(pattern: "<\\|[^|]*\\|>")
        func clean(_ s: String) -> String {
            special.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var out: [(text: String, words: [HeardWord])] = []
        for r in results {
            for seg in r.segments {
                let words = (seg.words ?? []).map { HeardWord(text: clean($0.word), start: Double($0.start), end: Double($0.end)) }
                    .filter { !$0.text.isEmpty }
                let text = clean(seg.text)
                if !text.isEmpty && !words.isEmpty { out.append((text, words)) }
            }
        }
        return out.sorted { ($0.words.first?.start ?? 0) < ($1.words.first?.start ?? 0) }
    }

    // MARK: - reverse lookup

    private func lyricsText(_ h: LrcHit) -> String {
        if let s = h.synced { return parseLRC(s).map(\.1).joined(separator: " ") }
        return h.plain ?? ""
    }

    private func reverseLookup(heard: [(text: String, words: [HeardWord])], heardText: String, duration: Double) async -> LrcHit? {
        // A distinctive snippet: a few lines from the first third, skipping very short ones.
        let lines = heard.map(\.text).filter { $0.count >= 4 }
        let start = min(lines.count / 3, max(0, lines.count - 3))
        let snippets = [lines.dropFirst(start).prefix(2).joined(separator: " "), lines.prefix(2).joined(separator: " ")]
            .filter { !$0.isEmpty }
        var candidates: [LrcHit] = []
        var tried = Set<String>()
        for s in snippets {
            for (title, artist) in await geniusSearch(String(s.prefix(60))).prefix(4) where tried.insert("\(title)|\(artist)").inserted {
                candidates += await LrcLib.search(title: title, artist: artist)
            }
        }
        // Keep the candidate whose lyrics best contain what was heard.
        let scored = LrcLib.rank(candidates, duration: duration)
            .map { ($0, LyricsAligner.similarity(heardText, lyricsText($0))) }
            .sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= 0.35 else { return nil }
        return best.0
    }

    /// A sung line -> songs (Genius) -> their lyrics on LRCLIB.
    func searchByLine(_ line: String) async -> [LrcHit] {
        var hits: [LrcHit] = []
        for (t, a) in await geniusSearch(line).prefix(5) { hits += await LrcLib.search(title: t, artist: a) }
        return hits
    }

    /// Genius search matches lyric snippets; only title and artist are used.
    /// With a token: the official API. Without: the lyric search genius.com's
    /// own site uses (no key, unofficial, may change).
    private func geniusSearch(_ q: String) async -> [(String, String)] {
        let token = UserDefaults.standard.string(forKey: "geniusToken") ?? ""
        var c = URLComponents(string: token.isEmpty ? "https://genius.com/api/search/lyric" : "https://api.genius.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: q)]
        var req = URLRequest(url: c.url!, timeoutInterval: 15)
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.setValue("StemDJ-Mac (https://github.com/znikang/ai-stemdj-mac)", forHTTPHeaderField: "User-Agent")
        guard let result = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
              let resp = o["response"] as? [String: Any] else { return [] }
        let hits = (resp["hits"] as? [[String: Any]])
            ?? (resp["sections"] as? [[String: Any]])?.flatMap { ($0["hits"] as? [[String: Any]]) ?? [] } ?? []
        return hits.compactMap { h in
            guard let r = h["result"] as? [String: Any], let title = r["title"] as? String else { return nil }
            let artist = (r["primary_artist"] as? [String: Any])?["name"] as? String ?? ""
            return (title, artist)
        }
    }
}
