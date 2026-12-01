import AVFoundation
import Foundation
import Network
import StemCore

/// Lets the Android app use this Mac as its separator, on the same Wi‑Fi.
///
/// Bonjour service `_stemdj._tcp`, plain HTTP/1.1 (one request per connection):
///   GET  /info                         -> {"name","app","stems"}
///   POST /pair  {"code","device"}      -> {"token","name"}     (code shown in the app)
///   POST /jobs?name=<file name>        body = audio file  -> {"id"}
///   GET  /jobs/<id>/stems/<stem>.m4a · /jobs/<id>/karaoke/{instrumental,vocals}.m4a   (AAC; .mp3 too; see mp3Work)
///   GET  /jobs/<id>                    -> {"status","progress","error","stems"}
///   GET  /jobs/<id>/stems/<stem>       -> 16-bit stereo WAV
///   GET  /jobs/<id>/lyrics             -> lyrics JSON (202 while Whisper runs, 404 none)
///   GET  /jobs/<id>/chords             -> chords JSON {"key","chords":[{t,d,root,quality,name}]}
///                                         (202 while it runs, 404 none / not asked for)
///   GET  /songs                        -> every song in this Mac's library:
///        [{"id","title","status","progress","duration","bpm","lyrics","chords","key","addedAt"}]
///        ("done" ones download with /jobs/<id>/stems/<stem>, no upload needed)
///   POST /songs/<id>/separate          -> separate again / retry a failed one
/// Everything except /info and /pair needs `Authorization: Bearer <token>`.
@MainActor
final class RemoteServer: ObservableObject {
    @Published private(set) var pairingCode = RemoteServer.newCode()
    @Published private(set) var status = "啟動中…"
    @Published private(set) var port: UInt16 = 0
    @Published private(set) var devices: [String: String] = [:]  // token -> device name

    private var listener: NWListener?
    private weak var library: Library?
    private let tokensKey = "remoteTokens"
    let name = Host.current().localizedName ?? "Mac"

    init() {
        devices = (UserDefaults.standard.dictionary(forKey: tokensKey) as? [String: String]) ?? [:]
    }

    func attach(_ library: Library) {
        guard self.library == nil else { return }
        self.library = library
        start()
    }

    func newPairingCode() { pairingCode = Self.newCode() }

    func forget(_ token: String) {
        devices[token] = nil
        UserDefaults.standard.set(devices, forKey: tokensKey)
    }

    static func newCode() -> String { String(format: "%04d", Int.random(in: 0...9999)) }

    // MARK: - listener

    private func start() {
        do {
            let params = NWParameters.tcp
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: name, type: "_stemdj._tcp")
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerState(state) }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.accept(conn) }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            status = "無法開始連線服務：\(error.localizedDescription)"
        }
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            port = listener?.port?.rawValue ?? 0
            status = "等待手機連線（同一個 Wi‑Fi）"
        case .failed(let e):
            status = "連線服務停止：\(e.localizedDescription)，3 秒後重試"
            listener?.cancel()
            listener = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.start() }
        default:
            break
        }
    }

    private func accept(_ conn: NWConnection) {
        let c = HTTPConnection(conn) { [weak self] req, reply in
            Task { @MainActor in
                guard let self else { return reply(.json(503, ["error": "server gone"])) }
                // Making an MP3 takes seconds: off the main actor (the UI keeps going).
                if let work = self.mp3Work(req) {
                    Task.detached(priority: .userInitiated) { reply(work()) }
                } else {
                    reply(self.handle(req))
                }
            }
        }
        c.start()
    }

    // MARK: - routes

    private func handle(_ r: HTTPRequest) -> HTTPResponse {
        let parts = r.path.split(separator: "/").map(String.init)
        if r.method == "GET" && parts == ["info"] {
            return .json(200, ["name": name, "app": "StemDJ", "stems": kStemNames, "model": "BS-RoFormer SW", "mp3": true])
        }
        if r.method == "POST" && parts == ["pair"] {
            let body = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            guard let code = body["code"] as? String, code == pairingCode else {
                return .json(403, ["error": "配對碼不對"])
            }
            let token = UUID().uuidString
            devices[token] = (body["device"] as? String) ?? "Android"
            UserDefaults.standard.set(devices, forKey: tokensKey)
            pairingCode = Self.newCode()
            return .json(200, ["token": token, "name": name])
        }
        guard isAuthorized(r) else {
            return .json(401, ["error": "沒有配對"])
        }
        guard let library else { return .json(503, ["error": "not ready"]) }

        if r.method == "GET" && parts == ["songs"] {
            let list: [[String: Any]] = library.songs.map { s in
                var o: [String: Any] = ["id": s.id, "title": s.title, "duration": s.duration,
                                        "addedAt": s.addedAt.timeIntervalSince1970]
                switch s.status {
                case .queued: o["status"] = "queued"; o["progress"] = 0
                case .separating(let p): o["status"] = "separating"; o["progress"] = p
                case .done: o["status"] = "done"; o["progress"] = 1; o["stems"] = kStemNames
                case .failed(let m): o["status"] = "failed"; o["error"] = m
                }
                if let b = s.bpm { o["bpm"] = b }
                o["lyrics"] = s.lyrics == nil || s.lyrics == "pending" ? "pending"
                    : FileManager.default.fileExists(atPath: library.lyricsURL(s).path) ? "ready" : "none"
                o["chords"] = chordState(s)
                if let k = s.key { o["key"] = k }
                return o
            }
            return .jsonArray(200, list)
        }
        if r.method == "POST", parts.count == 3, parts[0] == "songs", parts[2] == "separate" {
            guard let s = library.songs.first(where: { $0.id == parts[1] }) else { return .json(404, ["error": "沒有這首"]) }
            if !s.status.isBusy { library.retry(s) }
            return .json(200, ["id": s.id])
        }
        if r.method == "POST", parts.count == 3, parts[0] == "jobs", parts[2] == "cancel" {
            guard let s = library.songs.first(where: { $0.id == parts[1] }) else { return .json(404, ["error": "沒有這首"]) }
            library.cancel(s)
            return .json(200, ["id": s.id])
        }
        if r.method == "POST" && parts == ["jobs"] {
            guard !r.body.isEmpty else { return .json(400, ["error": "沒有收到檔案"]) }
            let fileName = sanitize(r.query["name"] ?? "song.mp3")
            let dir = library.root.appendingPathComponent("incoming/\(UUID().uuidString.prefix(8))", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(fileName)
                try r.body.write(to: url)
                guard let id = Library.fileID(url) else { return .json(500, ["error": "讀不了檔案"]) }
                library.add([url])
                return .json(200, ["id": id])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }
        if r.method == "GET", parts.count >= 2, parts[0] == "jobs" {
            guard let song = library.songs.first(where: { $0.id == parts[1] }) else {
                return .json(404, ["error": "沒有這首"])
            }
            if parts.count == 2 {
                var o: [String: Any] = ["id": song.id, "title": song.title]
                switch song.status {
                case .queued: o["status"] = "queued"; o["progress"] = 0
                case .separating(let p): o["status"] = "separating"; o["progress"] = p
                case .done: o["status"] = "done"; o["progress"] = 1; o["stems"] = kStemNames
                    o["seconds"] = song.separationSeconds
                    // lyrics: "pending" while Whisper runs; the phone polls /lyrics until ready
                    o["lyrics"] = song.lyrics == nil || song.lyrics == "pending" ? "pending"
                        : FileManager.default.fileExists(atPath: library.lyricsURL(song).path) ? "ready" : "none"
                    o["chords"] = chordState(song)
                    if let k = song.key { o["key"] = k }
                case .failed(let m): o["status"] = "failed"; o["error"] = m
                }
                return .json(200, o)
            }
            if parts.count == 4, parts[2] == "stems", let i = kStemNames.firstIndex(of: parts[3]) {
                guard song.status == .done else { return .json(409, ["error": "還沒分完"]) }
                let url = library.stemFiles(song)[i]
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    return .json(404, ["error": "找不到分軌檔"])
                }
                return HTTPResponse(status: 200, contentType: "audio/wav", body: data)
            }
            if parts.count == 3, parts[2] == "lyrics" {
                let url = library.dir(song).appendingPathComponent("lyrics.json")
                guard let data = try? Data(contentsOf: url) else {
                    if song.status == .done, song.lyrics == nil || song.lyrics == "pending" {
                        return .json(202, ["status": "pending"])
                    }
                    return .json(404, ["error": "沒有歌詞"])
                }
                return HTTPResponse(status: 200, contentType: "application/json", body: data)
            }
            if parts.count == 3, parts[2] == "chords" {
                guard let data = try? Data(contentsOf: library.chordsURL(song)) else {
                    if chordState(song) == "pending" { return .json(202, ["status": "pending"]) }
                    return .json(404, ["error": "沒有和弦"])
                }
                return HTTPResponse(status: 200, contentType: "application/json", body: data)
            }
        }
        return .json(404, ["error": "unknown path"])
    }

    private func isAuthorized(_ r: HTTPRequest) -> Bool {
        guard let auth = r.headers["authorization"], auth.hasPrefix("Bearer ") else { return false }
        return devices[String(auth.dropFirst(7))] != nil
    }

    /**
     * Compressed downloads, a fifth of the WAVs over Wi-Fi — .m4a (AAC 256 kbps,
     * what the phones keep) or .mp3 (320 kbps):
     *   GET /jobs/<id>/stems/<stem>.m4a          one stem (the DJ apps)
     *   GET /jobs/<id>/karaoke/instrumental.m4a  every stem but the vocals, mixed (the karaoke app)
     *   GET /jobs/<id>/karaoke/vocals.m4a        the vocals
     * Made on the first request and kept next to the stems (made again when the
     * stems are newer). Returns the work to run off the main actor, or nil for
     * any other request.
     */
    private func mp3Work(_ r: HTTPRequest) -> (() -> HTTPResponse)? {
        let parts = r.path.split(separator: "/").map(String.init)
        guard r.method == "GET", parts.count == 4, parts[0] == "jobs",
              parts[3].hasSuffix(".mp3") || parts[3].hasSuffix(".m4a") else { return nil }
        let aac = parts[3].hasSuffix(".m4a")
        let name = String(parts[3].dropLast(4))
        let vocalsIndex = kStemNames.firstIndex(of: "vocals") ?? 3
        let pick: [Int]
        switch parts[2] {
        case "stems":
            guard let i = kStemNames.firstIndex(of: name) else { return nil }
            pick = [i]
        case "karaoke" where name == "instrumental":
            pick = kStemNames.indices.filter { $0 != vocalsIndex }
        case "karaoke" where name == "vocals":
            pick = [vocalsIndex]
        default:
            return nil
        }
        guard isAuthorized(r) else { return { .json(401, ["error": "沒有配對"]) } }
        guard let library, let song = library.songs.first(where: { $0.id == parts[1] }) else {
            return { .json(404, ["error": "沒有這首"]) }
        }
        guard song.status == .done else { return { .json(409, ["error": "還沒分完"]) } }
        let files = library.stemFiles(song)
        let sources = pick.filter { $0 < files.count }.map { files[$0] }
        let cache = library.dir(song).appendingPathComponent("enc_\(parts[2])_\(name).\(aac ? "m4a" : "mp3")")
        return { Self.encoded(of: sources, cache: cache, aac: aac) }
    }

    /// [sources] (stem WAVs) summed and encoded (AAC or MP3) to [cache] unless it is already there and newer.
    nonisolated private static func encoded(of sources: [URL], cache: URL, aac: Bool) -> HTTPResponse {
        let fm = FileManager.default
        func modified(_ u: URL) -> Date {
            ((try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date) ?? .distantPast
        }
        guard !sources.isEmpty else { return .json(404, ["error": "找不到分軌檔"]) }
        do {
            let newest = sources.map(modified).max() ?? .distantPast
            if !fm.fileExists(atPath: cache.path) || modified(cache) < newest {
                var mix = try AudioIO.decode(sources[0])
                for u in sources.dropFirst() {
                    let a = try AudioIO.decode(u)
                    let n = min(mix.count, a.count)
                    for k in 0..<n {
                        mix.left[k] += a.left[k]
                        mix.right[k] += a.right[k]
                    }
                }
                // The extension tells AVAudioFile the container: keep it last.
                let tmp = cache.deletingLastPathComponent().appendingPathComponent("part-" + cache.lastPathComponent)
                try? fm.removeItem(at: tmp)
                if aac { try writeM4a(mix, to: tmp) } else { try AudioIO.writeMp3(mix, to: tmp) }
                try? fm.removeItem(at: cache)
                try fm.moveItem(at: tmp, to: cache)
            }
            let data = try Data(contentsOf: cache, options: .mappedIfSafe)
            return HTTPResponse(status: 200, contentType: aac ? "audio/mp4" : "audio/mpeg", body: data)
        } catch {
            return .json(500, ["error": error.localizedDescription])
        }
    }

    /// AAC-LC 256 kbps in an .m4a (AVFoundation's encoder), the phones' storage format.
    nonisolated private static func writeM4a(_ a: StereoAudio, to url: URL) throws {
        let rate = AudioIO.sampleRate
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false) else {
            throw AudioIOError.cannotWrite("AAC 格式")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 32_768
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunk)),
              let ch = buf.floatChannelData else { throw AudioIOError.cannotWrite("記憶體不足") }
        var pos = 0
        while pos < a.count {
            let n = min(chunk, a.count - pos)
            for i in 0..<n {
                ch[0][i] = max(-1, min(1, a.left[pos + i]))   // a sum of stems can go over full scale
                ch[1][i] = max(-1, min(1, a.right[pos + i]))
            }
            buf.frameLength = AVAudioFrameCount(n)
            try file.write(from: buf)
            pos += n
        }
    }

    /// "ready", "pending" (queued / running), "none" (not asked for, or nothing found).
    private func chordState(_ s: Song) -> String {
        if s.chords == "done", let library, FileManager.default.fileExists(atPath: library.chordsURL(s).path) { return "ready" }
        return s.chords == "want" || s.chords == "pending" ? "pending" : "none"
    }

    private func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let clean = String(s.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) })
        return clean.isEmpty || clean.hasPrefix(".") ? "song.mp3" : String(clean.prefix(120))
    }
}

// MARK: - minimal HTTP/1.1 over NWConnection

struct HTTPRequest {
    var method = ""
    var path = ""
    var query: [String: String] = [:]
    var headers: [String: String] = [:]  // lower-cased names
    var body = Data()
}

struct HTTPResponse {
    var status: Int
    var contentType: String
    var body: Data

    static func json(_ status: Int, _ obj: [String: Any]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    static func jsonArray(_ status: Int, _ list: [[String: Any]]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8)
        return HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data)
    }
}

/// One request per connection (`Connection: close`), bodies up to 500 MB.
final class HTTPConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let handler: (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void
    private var buffer = Data()
    private var request: HTTPRequest?
    private var bodyLength = 0
    private static let maxBody = 500 << 20

    init(_ conn: NWConnection, handler: @escaping (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void) {
        self.conn = conn
        self.handler = handler
    }

    func start() {
        conn.start(queue: .main)
        receive()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, error in
            if let data { buffer.append(data) }
            if error != nil { conn.cancel(); return }
            if request == nil, let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard let head = String(data: buffer[..<end.lowerBound], encoding: .utf8), let r = parseHead(head) else {
                    return send(.json(400, ["error": "bad request"]))
                }
                request = r
                bodyLength = Int(r.headers["content-length"] ?? "0") ?? 0
                if bodyLength > Self.maxBody { return send(.json(413, ["error": "檔案太大"])) }
                buffer.removeSubrange(..<end.upperBound)
            }
            if var r = request, buffer.count >= bodyLength {
                r.body = buffer.prefix(bodyLength)
                request = nil
                handler(r) { [self] resp in send(resp) }
                return
            }
            if done { conn.cancel(); return }
            receive()
        }
    }

    private func parseHead(_ head: String) -> HTTPRequest? {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        var r = HTTPRequest()
        r.method = String(first[0])
        let target = String(first[1])
        let comps = URLComponents(string: "http://x" + target)
        r.path = comps?.path ?? target
        for item in comps?.queryItems ?? [] { r.query[item.name] = item.value ?? "" }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            r.headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return r
    }

    private func send(_ resp: HTTPResponse) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                      409: "Conflict", 413: "Payload Too Large", 500: "Internal Server Error", 503: "Service Unavailable"][resp.status] ?? "OK"
        var head = "HTTP/1.1 \(resp.status) \(reason)\r\n"
        head += "Content-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(resp.body)
        conn.send(content: out, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }
}
