import Foundation
import StemCore

/// Compressed copies of a song's stems for the phones, kept next to the stems
/// (enc_<group>_<name>.<ext>): one per stem for the DJ apps (group "stems"),
/// instrumental + vocals for the karaoke app (group "karaoke"). AAC .m4a (what
/// the phones keep) or MP3. Made right after a separation (`prepare`), or on the
/// first request for one that isn't there yet (RemoteServer).
enum PhoneFiles {
    static let vocalsIndex = kStemNames.firstIndex(of: "vocals") ?? 3
    /// The guitar stem split by panning (Library.splitGuitar), when it was split.
    static let guitarNames = ["guitar1", "guitar2"]

    static func cache(dir: URL, group: String, name: String, aac: Bool) -> URL {
        dir.appendingPathComponent("enc_\(group)_\(name).\(aac ? "m4a" : "mp3")")
    }

    /// The stems a file is made of, or nil for an unknown one.
    static func sources(group: String, name: String, stems: [URL]) -> [URL]? {
        let pick: [Int]
        switch group {
        case "stems" where guitarNames.contains(name):
            guard let folder = stems.first?.deletingLastPathComponent() else { return nil }
            let f = folder.appendingPathComponent("\(name).wav")
            return FileManager.default.fileExists(atPath: f.path) ? [f] : nil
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
        return pick.filter { $0 < stems.count }.map { stems[$0] }
    }

    /// `sources` summed and encoded into `cache`, unless it is there and newer than they are. Blocking.
    static func make(_ sources: [URL], cache: URL, aac: Bool) throws {
        let fm = FileManager.default
        func modified(_ u: URL) -> Date {
            ((try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date) ?? .distantPast
        }
        guard !sources.isEmpty else { throw AudioIOError.cannotRead("找不到分軌檔") }
        let newest = sources.map(modified).max() ?? .distantPast
        if fm.fileExists(atPath: cache.path) && modified(cache) >= newest { return }
        var mix = try AudioIO.decode(sources[0])
        for u in sources.dropFirst() {
            let a = try AudioIO.decode(u)
            let n = min(mix.count, a.count)
            for k in 0..<n {
                mix.left[k] += a.left[k]
                mix.right[k] += a.right[k]
            }
        }
        // Unique per call (a phone may ask while `prepare` makes the same file); the extension stays last.
        let tmp = cache.deletingLastPathComponent()
            .appendingPathComponent("part-\(UUID().uuidString.prefix(8))-" + cache.lastPathComponent)
        defer { try? fm.removeItem(at: tmp) }
        if aac { try AudioIO.writeM4a(mix, to: tmp) } else { try AudioIO.writeMp3(mix, to: tmp) }
        try? fm.removeItem(at: cache)
        try fm.moveItem(at: tmp, to: cache)
    }

    /// Every AAC file the phones ask for, made now, so their downloads start at once
    /// (the karaoke app's two first when it sent the song).
    static func prepare(stems: [URL], dir: URL, karaokeFirst: Bool = false) {
        let karaoke: [(String, String)] = [("karaoke", "instrumental"), ("karaoke", "vocals")]
        let all: [(String, String)] = (kStemNames + guitarNames).map { ("stems", $0) }  // no guitar1/2: skipped
        let jobs = karaokeFirst ? karaoke + all : all + karaoke
        for (group, name) in jobs {
            guard let src = sources(group: group, name: name, stems: stems) else { continue }
            try? make(src, cache: cache(dir: dir, group: group, name: name, aac: true), aac: true)
        }
    }
}
