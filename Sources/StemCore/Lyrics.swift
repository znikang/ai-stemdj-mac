import AVFoundation
import Foundation

// MARK: - shared lyrics format (lyrics.json, also sent to the phone)

/// One word (Latin) or character (CJK) with its start and length in ms.
public struct LyricWord: Codable, Equatable {
    public var t: Int
    public var d: Int
    public var w: String
    public init(t: Int, d: Int, w: String) { self.t = t; self.d = d; self.w = w }
}

public struct LyricLineOut: Codable, Equatable {
    public var t: Int              // line start, ms
    public var text: String
    public var words: [LyricWord]  // empty = line timing only
    public init(t: Int, text: String, words: [LyricWord] = []) { self.t = t; self.text = text; self.words = words }
}

public struct SongLyricsOut: Codable {
    /// "aligned" (LRCLIB text, timing from the vocals), "lrclib" (LRCLIB timing),
    /// "whisper" (recognised from the vocals)
    public var source: String
    public var trackName: String
    public var artistName: String
    public var matched: Double      // share of lyric units found in the vocals (aligned only)
    public var lines: [LyricLineOut]
    /// Why LRCLIB's lyrics were not used (whisper only), for the label.
    public var note: String?
    /// The recognizer and how it did ("SenseVoice small，聽 12 秒"), to compare models.
    public var model: String?
    /// User shift, ms (+ = later). Same field as the phones' lyrics.
    public var offsetMs: Int?
    /// "This line starts now" marks: [line index, ms in this recording]. Between marks
    /// the timing is stretched linearly (fixes stretches where it runs early / late).
    public var anchors: [[Int]]?
    public init(source: String, trackName: String, artistName: String, matched: Double = 0, lines: [LyricLineOut], note: String? = nil) {
        self.source = source; self.trackName = trackName; self.artistName = artistName; self.matched = matched; self.lines = lines
        self.note = note
    }

    /// Original time (ms) -> time in this recording (marks + offset). As on the phones.
    public func warp(_ t: Int) -> Int {
        var r = t
        let pts = (anchors ?? []).compactMap { a -> (Int, Int)? in
            guard a.count == 2, lines.indices.contains(a[0]) else { return nil }
            return (lines[a[0]].t, a[1])
        }.sorted { $0.0 < $1.0 }
        if let first = pts.first, let last = pts.last {
            if t <= first.0 { r = t + (first.1 - first.0) }
            else if t >= last.0 { r = t + (last.1 - last.0) }
            else if let k = pts.lastIndex(where: { $0.0 <= t }), k + 1 < pts.count {
                let (o0, n0) = pts[k], (o1, n1) = pts[k + 1]
                r = o1 == o0 ? n0 : n0 + (t - o0) * (n1 - n0) / (o1 - o0)
            }
        }
        return r + (offsetMs ?? 0)
    }

    public func time(of i: Int) -> Int { warp(lines[i].t) }

    /// Line `i` with its times in this recording.
    public func timedLine(_ i: Int) -> LyricLineOut {
        var ln = lines[i]
        ln.t = warp(ln.t)
        ln.words = ln.words.map { LyricWord(t: warp($0.t), d: $0.d, w: $0.w) }
        return ln
    }

    /// Index of the line sung at `ms`, nil before the first.
    public func lineAt(_ ms: Int) -> Int? {
        var lo = 0, hi = lines.count - 1
        var ans: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if time(of: mid) <= ms { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans
    }

    /// Marks line `index` as starting at `ms`; marks now out of order are dropped.
    public func withAnchor(_ index: Int, at ms: Int) -> SongLyricsOut {
        var l = self
        let at = ms - (offsetMs ?? 0)
        let kept = (anchors ?? []).filter { a in
            guard a.count == 2, a[0] != index else { return false }
            return a[0] < index ? a[1] < at : a[1] > at
        }
        l.anchors = (kept + [[index, at]]).sorted { $0[0] < $1[0] }
        return l
    }
}

// MARK: - tags

public struct SongTags {
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Double
    public init(title: String, artist: String, album: String, duration: Double) {
        self.title = title; self.artist = artist; self.album = album; self.duration = duration
    }
}

/// Title / artist / album from the file's tags, else "Artist - Title" in the file name.
public func readSongTags(_ url: URL) async -> SongTags {
    var title = "", artist = "", album = ""
    var duration = 0.0
    let asset = AVURLAsset(url: url)
    if let d = try? await asset.load(.duration) { duration = d.seconds.isFinite ? d.seconds : 0 }
    if let items = try? await asset.load(.commonMetadata) {
        for item in items {
            guard let key = item.commonKey, let v = try? await item.load(.stringValue) else { continue }
            switch key {
            case .commonKeyTitle: title = v
            case .commonKeyArtist: artist = v
            case .commonKeyAlbumName: album = v
            default: break
            }
        }
    }
    if title.trimmingCharacters(in: .whitespaces).isEmpty {
        let f = tagsFromFileName(url, duration: duration)
        title = f.title
        if artist.isEmpty { artist = f.artist }
    }
    return SongTags(title: title, artist: artist, album: album, duration: duration)
}

/// Title and artist from a file name: "01 - Artist - Title (Official MV).mp3".
public func tagsFromFileName(_ url: URL, duration: Double) -> SongTags {
    var title = "", artist = ""
    do {
        var base = url.deletingPathExtension().lastPathComponent
        base = base.replacingOccurrences(of: #"^\d{1,3}[\s._-]+"#, with: "", options: .regularExpression)
        base = base.replacingOccurrences(of: #"\s*[(\[【][^)\]】]*(official|mv|lyric|audio|video|官方|歌詞)[^)\]】]*[)\]】]"#,
                                         with: "", options: [.regularExpression, .caseInsensitive])
        let parts = base.components(separatedBy: " - ")
        if parts.count >= 2 {
            if artist.isEmpty { artist = parts[0].trimmingCharacters(in: .whitespaces) }
            title = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespaces)
        } else {
            title = base.trimmingCharacters(in: .whitespaces)
        }
        title = cleanVideoTitle(title)
    }
    return SongTags(title: title, artist: artist, album: "", duration: duration)
}

/// A video's title -> the song's: 「I for You」MV -> I for You; "Song" (Official Video) -> Song;
/// a trailing MV / PV / Official Video / Lyric Video without brackets goes too.
public func cleanVideoTitle(_ s: String) -> String {
    var t = s
    if let re = try? NSRegularExpression(pattern: "[「『“\"]([^」』”\"]+)[」』”\"]"),
       let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
       let r = Range(m.range(at: 1), in: t) {
        t = String(t[r])
    }
    t = t.replacingOccurrences(of: #"\s*[(\[【][^)\]】]*(official|mv|pv|lyric|audio|video|live|官方|歌詞)[^)\]】]*[)\]】]"#,
                               with: "", options: [.regularExpression, .caseInsensitive])
    t = t.replacingOccurrences(of: #"\s*(official\s*)?(music\s*)?(mv|pv|m/v|video|lyric\s*video|audio)\s*$"#,
                               with: "", options: [.regularExpression, .caseInsensitive])
    let out = t.trimmingCharacters(in: .whitespaces)
    return out.isEmpty ? s : out
}

// MARK: - LRCLIB

public struct LrcHit: Identifiable, Sendable {
    public var id: Int
    public var trackName: String
    public var artistName: String
    public var duration: Double
    public var synced: String?
    public var plain: String?
    public var instrumental: Bool

    public init(id: Int, trackName: String, artistName: String, duration: Double, synced: String?, plain: String?,
                instrumental: Bool = false) {
        self.id = id; self.trackName = trackName; self.artistName = artistName; self.duration = duration
        self.synced = synced; self.plain = plain; self.instrumental = instrumental
    }

    /// Lyrics already chosen (a song's LRCLIB-based lyrics) as a hit to time again.
    public init(lyrics l: SongLyricsOut) {
        let lrc = l.lines.map { ln -> String in
            let t = max(0, ln.t)
            return String(format: "[%02d:%05.2f]", t / 60_000, Double(t % 60_000) / 1000) + ln.text
        }.joined(separator: "\n")
        self.init(id: 0, trackName: l.trackName, artistName: l.artistName, duration: 0, synced: lrc, plain: nil)
    }
}

/// https://lrclib.net: free, open lyrics database (time-synced LRC), no key.
public enum LrcLib {
    static let ua = "StemDJ-Mac (https://github.com/znikang/ai-stemdj-mac)"

    public static func get(_ t: SongTags) async -> LrcHit? {
        guard !t.title.isEmpty, !t.artist.isEmpty else { return nil }
        var q = [URLQueryItem(name: "track_name", value: t.title), URLQueryItem(name: "artist_name", value: t.artist)]
        if !t.album.isEmpty { q.append(URLQueryItem(name: "album_name", value: t.album)) }
        if t.duration > 0 { q.append(URLQueryItem(name: "duration", value: String(Int(t.duration.rounded())))) }
        guard let data = await fetch("get", q), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return hit(o)
    }

    /// q = free text (title/artist; LRCLIB may also match lyric text).
    public static func search(q: String) async -> [LrcHit] {
        guard let data = await fetch("search", [URLQueryItem(name: "q", value: q)]),
              let a = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return a.map(hit)
    }

    public static func search(title: String, artist: String) async -> [LrcHit] {
        var q = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty { q.append(URLQueryItem(name: "artist_name", value: artist)) }
        guard let data = await fetch("search", q),
              let a = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return a.map(hit)
    }

    /// Prefers synced lyrics and a length within 4 s of the song.
    public static func rank(_ hits: [LrcHit], duration: Double) -> [LrcHit] {
        hits.filter { !$0.instrumental && ($0.synced != nil || $0.plain != nil) }
            .sorted { a, b in
                func key(_ h: LrcHit) -> (Int, Int, Double) {
                    let dd = duration > 0 ? abs(h.duration - duration) : 0
                    return (dd > 4 ? 1 : 0, h.synced == nil ? 1 : 0, dd)
                }
                return key(a) < key(b)
            }
    }

    public static func find(_ t: SongTags) async -> LrcHit? {
        if let h = await get(t), h.synced != nil || h.plain != nil { return h }
        var hits = await search(title: t.title, artist: t.artist)
        if hits.isEmpty, !t.artist.isEmpty { hits = await search(q: "\(t.artist) \(t.title)") }
        return rank(hits, duration: t.duration).first
    }

    static func hit(_ o: [String: Any]) -> LrcHit {
        func str(_ k: String) -> String? { (o[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return LrcHit(id: o["id"] as? Int ?? 0, trackName: str("trackName") ?? "", artistName: str("artistName") ?? "",
                      duration: o["duration"] as? Double ?? Double(o["duration"] as? Int ?? 0),
                      synced: str("syncedLyrics"), plain: str("plainLyrics"), instrumental: o["instrumental"] as? Bool ?? false)
    }

    static func fetch(_ endpoint: String, _ q: [URLQueryItem]) async -> Data? {
        var c = URLComponents(string: "https://lrclib.net/api/\(endpoint)")!
        c.queryItems = q
        var req = URLRequest(url: c.url!, timeoutInterval: 15)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let result = try? await URLSession.shared.data(for: req),
              (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return result.0
    }
}

/// LRC "[mm:ss.xx]text" -> (ms, text), sorted.
public func parseLRC(_ lrc: String) -> [(Int, String)] {
    let tag = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
    var out: [(Int, String)] = []
    for line in lrc.components(separatedBy: .newlines) {
        let ns = line as NSString
        let ms = tag.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard let last = ms.last else { continue }
        let text = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
        for m in ms {
            let mi = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let s = Int(ns.substring(with: m.range(at: 2))) ?? 0
            var frac = 0
            if m.range(at: 3).location != NSNotFound {
                let f = ns.substring(with: m.range(at: 3))
                frac = f.count == 1 ? (Int(f) ?? 0) * 100 : f.count == 2 ? (Int(f) ?? 0) * 10 : Int(f.prefix(3)) ?? 0
            }
            out.append((mi * 60_000 + s * 1000 + frac, text))
        }
    }
    return out.sorted { $0.0 < $1.0 }
}

// MARK: - alignment

/// A word Whisper heard, seconds.
public struct HeardWord: Codable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
}

public enum LyricsAligner {
    /// Character error rate of [heard] against [reference] (edit distance / reference length),
    /// on letters and digits after normalize (so 繁/简 and カタカナ/ひらがな don't count).
    public static func errorRate(reference: String, heard: String) -> Double? {
        let r = Array(normalize(reference).filter { $0.isLetter || $0.isNumber })
        let h = Array(normalize(heard).filter { $0.isLetter || $0.isNumber })
        guard !r.isEmpty else { return nil }
        var prev = Array(0...h.count)
        var cur = [Int](repeating: 0, count: h.count + 1)
        for i in 1...r.count {
            cur[0] = i
            for j in stride(from: 1, through: h.count, by: 1) {
                cur[j] = r[i - 1] == h[j - 1] ? prev[j - 1] : 1 + min(prev[j - 1], prev[j], cur[j - 1])
            }
            swap(&prev, &cur)
        }
        return Double(prev[h.count]) / Double(r.count)
    }

    /// Matching key: NFKC, lower case, katakana -> hiragana, traditional -> simplified.
    static func normalize(_ s: String) -> String {
        var t = s.precomposedStringWithCompatibilityMapping.lowercased()
        t = t.applyingTransform(StringTransform("Katakana-Hiragana"), reverse: false) ?? t
        t = t.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? t
        return t
    }

    static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0xFF66...0xFF9D).contains(v)
    }

    /// Units: each CJK character, each Latin/number word. Returns (display, key) pairs.
    static func units(_ text: String) -> [(String, String)] {
        var out: [(String, String)] = []
        var word = ""
        var memo: [String: String] = [:]  // ICU transforms are slow; songs repeat a lot
        func key(_ u: String) -> String {
            if let k = memo[u] { return k }
            let k = normalize(u)
            memo[u] = k
            return k
        }
        func flush() {
            if !word.isEmpty { out.append((word, key(word))); word = "" }
        }
        for c in text {
            if isCJK(c) {
                flush()
                out.append((String(c), key(String(c))))
            } else if c.isLetter || c.isNumber || c == "'" {
                word.append(c)
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    /// Aligns lyric lines to the words heard in the vocals (edit-distance DP over
    /// units) and returns lines with per-unit timing. `lrcTimes` (ms, one per line)
    /// fill in lines nothing was matched for. matched = share of units found.
    /// `extraHeard`: the same vocals heard again in another language (English, for
    /// Japanese lyrics with English in them): both go in, and each lyric unit matches
    /// whichever has it — no need to know which language each line is in.
    public static func align(lines: [String], lrcTimes: [Int]?, heard: [HeardWord],
                             extraHeard: [HeardWord] = []) -> (lines: [LyricLineOut], matched: Double) {
        // lyric units, with the line they belong to
        var lu: [(disp: String, key: String, line: Int)] = []
        for (li, l) in lines.enumerated() { for u in units(l) { lu.append((u.0, u.1, li)) } }
        // heard units, each with a time slice of its word
        func heardUnits(_ words: [HeardWord]) -> [(key: String, t: Double, d: Double)] {
            var heardUnits: [(key: String, t: Double, d: Double)] = []
            for w in words {
                let us = units(w.text)
                guard !us.isEmpty else { continue }
                let step = max(0.01, (w.end - w.start) / Double(us.count))
                for (k, u) in us.enumerated() { heardUnits.append((u.1, w.start + Double(k) * step, step)) }
            }
            // Whisper sometimes stamps a run of words with (nearly) the same time: tokens
            // squeezed at the end of a segment. They carry no real timing; matching them
            // piles whole lines onto one instant. Leave them out.
            var keep = [Bool](repeating: true, count: heardUnits.count)
            var a = 0
            while a < heardUnits.count {
                var e = a
                while e + 1 < heardUnits.count && heardUnits[e + 1].t - heardUnits[e].t < 0.04 { e += 1 }
                if e - a + 1 >= 3 { for x in a...e { keep[x] = false } }
                a = e + 1
            }
            return heardUnits.indices.filter { keep[$0] }.map { heardUnits[$0] }
        }
        let hu = extraHeard.isEmpty ? heardUnits(heard)
            : (heardUnits(heard) + heardUnits(extraHeard)).sorted { $0.t < $1.t }
        let n = lu.count, m = hu.count

        // Edit-distance alignment of lyric units to heard units. `allowed` (lyric
        // unit, heard time) limits where a unit may match.
        func match(_ allowed: ((Int, Double) -> Bool)?) -> (times: [Double?], durs: [Double?], count: Int) {
            var times = [Double?](repeating: nil, count: n)
            var durs = [Double?](repeating: nil, count: n)
            var count = 0
            guard n > 0 && m > 0 else { return (times, durs, 0) }
            func same(_ i: Int, _ j: Int) -> Bool { lu[i].key == hu[j].key && (allowed?(i, hu[j].t) ?? true) }
            let W = m + 1
            var cost = [Int32](repeating: 0, count: (n + 1) * W)
            var dir = [UInt8](repeating: 0, count: (n + 1) * W)  // 0 diag, 1 up (skip lyric), 2 left (skip heard)
            for i in 1...n { cost[i * W] = Int32(i); dir[i * W] = 1 }
            for j in 1...m { cost[j] = Int32(j); dir[j] = 2 }
            for i in 1...n {
                for j in 1...m {
                    // A mismatch costs as much as skipping both (no "substitution"): the cost
                    // then only counts matches, so a long stretch of other singing (the full
                    // version of a radio edit, a second recognizer's words) can't drag lyric
                    // units away from where they were really sung.
                    let d = cost[(i - 1) * W + j - 1] + (same(i - 1, j - 1) ? 0 : 2)
                    let u = cost[(i - 1) * W + j] + 1
                    let l = cost[i * W + j - 1] + 1
                    // Ties go to skipping the lyric unit: a heard unit then matches the
                    // earliest lyric unit it can (not a later repeat of the same word).
                    if u <= d && u <= l { cost[i * W + j] = u; dir[i * W + j] = 1 }
                    else if d <= l { cost[i * W + j] = d; dir[i * W + j] = 0 }
                    else { cost[i * W + j] = l; dir[i * W + j] = 2 }
                }
            }
            var i = n, j = m
            while i > 0 && j > 0 {
                switch dir[i * W + j] {
                case 0:
                    if same(i - 1, j - 1) {
                        times[i - 1] = hu[j - 1].t
                        durs[i - 1] = hu[j - 1].d
                        count += 1
                    }
                    i -= 1; j -= 1
                case 1: i -= 1
                default: j -= 1
                }
            }
            return (times, durs, count)
        }

        var r = match(nil)
        // With LRC line times, match again with each unit kept near its line's slot:
        // repeated lyrics (a chorus) can otherwise match the wrong repeat. The slots
        // move by the offset between the LRC and this recording — not one offset for
        // the whole song: a live version's solo, MC or extended intro shifts everything
        // after it. So each line uses the offset its neighbours agree on.
        var lineOff = [Double](repeating: 0, count: lines.count)
        if let lt = lrcTimes, lt.count >= lines.count {
            let unitLine: [Int] = lu.map { $0.line }
            func slots(_ off: [Double], pad: Double) -> (Int, Double) -> Bool {
                return { k, t in
                    let li = lu[k].line
                    let start = Double(lt[li]) / 1000 + off[li]
                    let end = (li + 1 < lt.count ? Double(lt[li + 1]) / 1000 : Double(lt[li]) / 1000 + 20) + off[li]
                    return t >= start - pad && t <= end + pad
                }
            }
            func refine(_ m: (times: [Double?], durs: [Double?], count: Int)) -> (times: [Double?], durs: [Double?], count: Int) {
                let first: [Double] = alignLocalOffsets(alignLineOffsets(lines.count, lt, unitLine, m.times))
                return match(slots(first, pad: 4))
            }
            // Two first guesses: anywhere (a live version whose solo shifts all after it a
            // lot) and within 20 s of the LRC's own times (a recording that sings a part
            // twice — the full version of a radio edit — else lets lines jump to the later
            // repeat). The one near the LRC unless the other finds clearly more.
            let free = refine(r)
            let near = refine(match(slots([Double](repeating: 0, count: lines.count), pad: 20)))
            r = free.count * 10 > near.count * 13 ? free : near
            // Final: heard lines their own; an unheard one a neighbour's (on its side of the solo).
            lineOff = alignFillOffsets(alignLineOffsets(lines.count, lt, unitLine, r.times), lt)
        }
        var times = r.times
        let durs = r.durs
        let matchedCount = r.count

        // Fill unmatched units: a line with no match at all goes to its LRC time
        // (when there is one); otherwise interpolate between matched neighbours
        // (same line first), else spread evenly.
        let known = times.indices.filter { times[$0] != nil }
        let matchedLines = Set(known.map { lu[$0].line })
        // Seconds per unit for an unheard line starting at `start`: the time until the
        // next heard unit / the next line's LRC time (minus a short gap), shared by its
        // units — 0.15...0.6 s each, so it neither races ahead of a slow song (a fixed
        // 0.25 s did) nor crawls through an instrumental break.
        func pace(_ line: Int, _ start: Double, _ q: Int?) -> Double {
            let count = max(1, lu.filter { $0.line == line }.count)
            var room = Double.greatestFiniteMagnitude
            if let q = q, let tq = times[q] { room = tq - start }
            if let lt = lrcTimes, line + 1 < lt.count, line + 1 < lineOff.count { room = min(room, Double(lt[line + 1]) / 1000 + lineOff[line + 1] - start) }
            if room == Double.greatestFiniteMagnitude { return 0.3 }
            return min(0.6, max(0.15, (room - 0.3) / Double(count)))
        }
        for k in 0..<n where times[k] == nil {
            let prev = known.last(where: { $0 < k })
            let next = known.first(where: { $0 > k })
            if let lt = lrcTimes, lu[k].line < lt.count, !matchedLines.contains(lu[k].line) {
                // whole line unheard: its LRC time, kept between its neighbours
                let firstOfLine = lu.firstIndex(where: { $0.line == lu[k].line }) ?? k
                var start = Double(lt[lu[k].line]) / 1000 + lineOff[lu[k].line]
                if let b = known.last(where: { $0 < firstOfLine }), let tb = times[b] { start = max(start, tb + 0.05) }
                var t = start + pace(lu[k].line, start, next) * Double(k - firstOfLine)
                if let q = next, let tq = times[q] { t = min(t, tq - 0.05) }
                times[k] = max(0, t)
            } else if let p = prev, let q = next, let tp = times[p], let tq = times[q] {
                let lerp = tp + (tq - tp) * Double(k - p) / Double(q - p)
                let sameP = lu[p].line == lu[k].line, sameQ = lu[q].line == lu[k].line
                // Across a pause between lines, stay next to the line's own sung part.
                if sameP && !sameQ { times[k] = min(lerp, tp + 0.3 * Double(k - p)) }
                else if sameQ && !sameP { times[k] = max(lerp, tq - 0.3 * Double(q - k)) }
                else { times[k] = lerp }
            } else if let lt = lrcTimes, lu[k].line < lt.count {
                let firstOfLine = lu.firstIndex(where: { $0.line == lu[k].line }) ?? k
                let start = Double(lt[lu[k].line]) / 1000 + (lu[k].line < lineOff.count ? lineOff[lu[k].line] : 0)
                times[k] = start + pace(lu[k].line, start, next) * Double(k - firstOfLine)
            } else if let p = prev, let tp = times[p] {
                times[k] = tp + 0.3 * Double(k - p)
            } else if let q = next, let tq = times[q] {
                times[k] = max(0, tq - 0.3 * Double(q - k))
            } else {
                times[k] = 0.3 * Double(k)
            }
        }
        // Keep time non-decreasing.
        for k in 1..<max(1, n) where (times[k] ?? 0) < (times[k - 1] ?? 0) { times[k] = times[k - 1] }
        // Line starts from the LRC plus the offset the heard lines around agree on (see
        // alignSnapToLrc), from each heard line's start as placed above.
        if let lt = lrcTimes, lt.count >= lines.count, n > 0 {
            var start = [Double?](repeating: nil, count: lines.count)
            for k in 0..<n {
                let li = lu[k].line
                guard matchedLines.contains(li), let t = times[k] else { continue }
                start[li] = min(start[li] ?? t, t)
            }
            alignSnapToLrc(lu.map { $0.line }, &times, lt, lines.count, start)
        }

        var out: [LyricLineOut] = []
        for (li, text) in lines.enumerated() {
            let idx = lu.indices.filter { lu[$0].line == li }
            if idx.isEmpty {
                // no singable units (e.g. "♪"): place by LRC time or after the previous line
                let t = lrcTimes.flatMap { li < $0.count ? $0[li] : nil } ?? (out.last.map { $0.t + 2000 } ?? 0)
                out.append(LyricLineOut(t: t, text: text))
                continue
            }
            var words: [LyricWord] = []
            for (pos, k) in idx.enumerated() {
                let t = times[k] ?? 0
                let nextT = pos + 1 < idx.count ? (times[idx[pos + 1]] ?? t) : t + (durs[k] ?? 0.3)
                let d = min(max(0.05, nextT - t), max(0.05, durs[k] ?? 0.6) * 3)
                words.append(LyricWord(t: Int(t * 1000), d: Int(d * 1000), w: lu[k].disp))
            }
            out.append(LyricLineOut(t: words.first?.t ?? 0, text: text, words: words))
        }
        return (out, n > 0 ? Double(matchedCount) / Double(n) : 0)
    }

    /// Lyrics of a shorter version (a radio edit, TV size) on the full song: the sung
    /// parts they don't cover — a second verse, a bridge, the choruses again — filled
    /// from what was heard: as the lyric lines that match it (a chorus again), else as
    /// the heard text. `coveredUntil` (s): everything before it counts as covered (lines
    /// with LRC times only, no words).
    public static func fillUncovered(_ aligned: [LyricLineOut], lines: [String],
                                     heard: [(text: String, words: [HeardWord])], extraHeard: [HeardWord] = [],
                                     coveredUntil: Double? = nil) -> [LyricLineOut] {
        let spans: [(Double, Double)] = aligned.compactMap { l in
            guard let f = l.words.first, let e = l.words.last else { return nil }
            return (Double(f.t) / 1000 - 0.7, Double(e.t + e.d) / 1000 + 0.7)
        }
        func covered(_ t: Double) -> Bool {
            if let c = coveredUntil, t < c { return true }
            return spans.contains { t >= $0.0 && t <= $0.1 }
        }
        let usable = lines.filter { units($0).count >= 2 }
        func joined(_ w: [HeardWord]) -> String {
            let cjk = w.contains { $0.text.contains(where: isCJK) }
            return w.map(\.text).joined(separator: cjk ? "" : " ")
        }
        var extra: [LyricLineOut] = []
        for seg in heard {
            let words = seg.words.filter { !covered($0.start) }
            // Mostly outside the lyrics' lines (not a word or two at a line's edge).
            guard words.count * 10 >= seg.words.count * 7, let a = words.first, let b = words.last else { continue }
            let other = extraHeard.filter { $0.start >= a.start - 0.3 && $0.start <= b.end + 0.3 && !covered($0.start) }
            let segUnits = words.reduce(0) { $0 + units($1.text).count }
            guard segUnits >= 2 else { continue }
            // The run of up to 4 lyric lines sung here, if any: most units found, few left over.
            var best: (lines: [LyricLineOut], score: Double)?
            for i in usable.indices {
                for len in 1...min(4, usable.count - i) {
                    let window = Array(usable[i..<(i + len)])
                    let n = window.reduce(0) { $0 + units($1).count }
                    let r = align(lines: window, lrcTimes: nil, heard: words, extraHeard: other)
                    let found = r.matched * Double(n)
                    guard r.matched >= 0.6, found >= 0.5 * Double(segUnits) else { continue }
                    let score = found - 0.5 * (Double(n) - found)
                    if best == nil || score > best!.score { best = (r.lines, score) }
                }
            }
            if let b = best {
                extra += b.lines
            } else {
                extra += linesFromWhisper([(text: words.count == seg.words.count ? seg.text : joined(words), words: words)])
            }
        }
        return (aligned + extra).sorted { $0.t < $1.t }
    }

    /// Lines straight from what Whisper heard (no lyrics found anywhere).
    public static func linesFromWhisper(_ segments: [(text: String, words: [HeardWord])]) -> [LyricLineOut] {
        segments.compactMap { seg in
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let first = seg.words.first else { return nil }
            let words = seg.words.map {
                LyricWord(t: Int($0.start * 1000), d: Int(max(0.05, $0.end - $0.start) * 1000),
                          w: $0.text.trimmingCharacters(in: .whitespaces))
            }
            return LyricLineOut(t: Int(first.start * 1000), text: text, words: words)
        }
    }

    /// 0…1: how much of `a` also appears, in order, in `b` (to check a lyrics guess).
    public static func similarity(_ a: String, _ b: String) -> Double {
        let ua = units(a).map(\.1), ub = units(b).map(\.1)
        guard !ua.isEmpty, !ub.isEmpty else { return 0 }
        // LCS length
        var prev = [Int](repeating: 0, count: ub.count + 1)
        for x in ua {
            var cur = [Int](repeating: 0, count: ub.count + 1)
            for (j, y) in ub.enumerated() { cur[j + 1] = x == y ? prev[j] + 1 : max(prev[j + 1], cur[j]) }
            prev = cur
        }
        return Double(prev[ub.count]) / Double(ua.count)
    }
}

// MARK: - per-section LRC offsets (the aligner; same as LyricsAligner.kt)

/// Per line: heard start minus LRC start (s), nil for a line not heard.
private func alignLineOffsets(_ count: Int, _ lt: [Int], _ unitLine: [Int], _ times: [Double?]) -> [Double?] {
    var first = [Double?](repeating: nil, count: count)
    for k in 0..<unitLine.count {
        let li = unitLine[k]
        guard li < count, k < times.count, let t = times[k] else { continue }
        first[li] = min(first[li] ?? t, t)
    }
    var out = [Double?](repeating: nil, count: count)
    for li in 0..<count {
        if let f = first[li] { out[li] = f - Double(lt[li]) / 1000 }
    }
    return out
}

/// Per line, the offset most heard lines around it agree on (within 1 s): the lines up
/// to 4 away, or the 3 nearest heard on each side when there are fewer. A few wrongly
/// matched lines (a chorus matched to another repeat) are outvoted.
private func alignLocalOffsets(_ off: [Double?]) -> [Double] {
    var heard: [Int] = []
    for i in 0..<off.count where off[i] != nil { heard.append(i) }
    var out = [Double](repeating: 0, count: off.count)
    if heard.isEmpty { return out }
    for li in 0..<off.count {
        var near: [Int] = heard.filter { abs($0 - li) <= 4 }
        if near.count < 3 {
            let byDistance = heard.sorted { (abs($0 - li), $0) < (abs($1 - li), $1) }
            near = Array(byDistance.prefix(6))
        }
        var v: [Double] = []
        for i in near { if let o = off[i] { v.append(o) } }
        var best: Double = v[0]
        var bestSupport = -1
        for c in v {
            var support = 0
            for o in v where abs(o - c) <= 1 { support += 1 }
            if support > bestSupport { best = c; bestSupport = support }
        }
        let agree: [Double] = v.filter { abs($0 - best) <= 1 }.sorted()
        out[li] = agree[agree.count / 2]
    }
    return out
}

/// Line starts from the LRC: each line at its LRC time plus the offset the heard lines
/// around it agree on (alignLocalOffsets), not at its own heard start. When the LRC fits
/// the recording its times beat any one recognised line (a misheard first word or a
/// stray match pulls a line 1-2 s off); a stretch the recording shifts as a whole (a
/// live solo, an LRC that drifts) still moves, because several neighbours agree on it.
/// Each line's units move with it. Same as LyricsAligner.kt snapToLrc.
private func alignSnapToLrc(_ unitLine: [Int], _ times: inout [Double?], _ lt: [Int], _ count: Int, _ heardStart: [Double?]) {
    var off = [Double?](repeating: nil, count: count)
    for li in 0..<count { if let h = heardStart[li] { off[li] = h - Double(lt[li]) / 1000 } }
    guard off.compactMap({ $0 }).count >= 3 else { return }
    let local = alignLocalOffsets(off)
    // heard lines: what their neighbours agree on; unheard: a neighbour's (on its side of a solo)
    let smooth = alignFillOffsets((0..<count).map { i -> Double? in off[i] != nil ? local[i] : nil }, lt)
    let target = (0..<count).map { Double(lt[$0]) / 1000 + smooth[$0] }
    var first = [Int](repeating: -1, count: count)
    for k in unitLine.indices where first[unitLine[k]] < 0 { first[unitLine[k]] = k }
    for li in 0..<count {
        let f = first[li]
        guard f >= 0, let tf = times[f] else { continue }
        let delta = target[li] - tf
        for k in unitLine.indices where unitLine[k] == li { times[k] = (times[k] ?? tf) + delta }
    }
    // A line must end before the next one starts: squeeze its tail.
    for li in 0..<count {
        guard let next = (li + 1..<max(li + 1, count)).first(where: { first[$0] >= 0 }) else { continue }
        let nextStart = target[next]
        let idx = unitLine.indices.filter { unitLine[$0] == li }
        guard let a = idx.first, let b = idx.last, let start = times[a], let end = times[b] else { continue }
        let room = nextStart - 0.1 - start
        if end - start > room && room > 0 {
            let scale = room / (end - start)
            for k in idx { times[k] = start + ((times[k] ?? start) - start) * scale }
        }
    }
}

/// Offsets for every line: heard lines keep theirs; an unheard line takes the previous
/// heard line's, unless the biggest LRC gap between those two heard lines comes before
/// it (a solo / MC that is longer or shorter live): then the next heard line's.
private func alignFillOffsets(_ off: [Double?], _ lt: [Int]) -> [Double] {
    var heard: [Int] = []
    for i in 0..<off.count where off[i] != nil { heard.append(i) }
    var out = [Double](repeating: 0, count: off.count)
    if heard.isEmpty { return out }
    for li in 0..<off.count {
        if let o = off[li] { out[li] = o; continue }
        let p = heard.last(where: { $0 < li })
        let q = heard.first(where: { $0 > li })
        guard let pp = p, let op = off[pp] else { out[li] = q.flatMap { off[$0] } ?? 0; continue }
        guard let qq = q, let oq = off[qq] else { out[li] = op; continue }
        if abs(op - oq) <= 1 { out[li] = op; continue }
        var gapAt = pp
        for i in pp..<qq where lt[i + 1] - lt[i] > lt[gapAt + 1] - lt[gapAt] { gapAt = i }
        out[li] = gapAt < li ? oq : op
    }
    return out
}
