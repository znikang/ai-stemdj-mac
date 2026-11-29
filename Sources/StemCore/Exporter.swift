import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable {
    case mp3 = "MP3 320k"
    case wav = "WAV 無損"
    public var id: String { rawValue }
    var ext: String { self == .mp3 ? "mp3" : "wav" }
}

public enum Exporter {
    /// Writes `<song> - <label>.<ext>` into `folder` for each chosen stem. Returns written files.
    @discardableResult
    public static func exportStems(_ stemFiles: [URL], which: [Int], song: String,
                                   format: ExportFormat, to folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var out: [URL] = []
        for i in which {
            let dest = folder.appendingPathComponent("\(safe(song)) - \(kStemLabels[i]).\(format.ext)")
            try? FileManager.default.removeItem(at: dest)
            if format == .wav {
                try FileManager.default.copyItem(at: stemFiles[i], to: dest)
            } else {
                try AudioIO.writeMp3(try AudioIO.read(stemFiles[i]), to: dest)
            }
            out.append(dest)
        }
        return out
    }

    /// Mixes the chosen stems into one file. Name: 混音 (all), 伴奏 (all but vocals), else the labels.
    @discardableResult
    public static func exportMix(_ stemFiles: [URL], which: [Int], song: String,
                                 format: ExportFormat, to folder: URL) throws -> URL {
        precondition(!which.isEmpty)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let all = Array(0..<stemFiles.count)
        let name: String
        if which.sorted() == all { name = "混音" }
        else if which.sorted() == all.filter({ $0 != 3 }) { name = "伴奏" }
        else { name = which.sorted().map { kStemLabels[$0] }.joined(separator: "+") }
        var mix: StereoAudio?
        for i in which {
            let a = try AudioIO.read(stemFiles[i])
            if var m = mix {
                let n = min(m.count, a.count)
                for k in 0..<n {
                    m.left[k] += a.left[k]
                    m.right[k] += a.right[k]
                }
                mix = m
            } else {
                mix = a
            }
        }
        let dest = folder.appendingPathComponent("\(safe(song)) - \(name).\(format.ext)")
        try? FileManager.default.removeItem(at: dest)
        if format == .wav { try AudioIO.writeWav(mix!, to: dest) } else { try AudioIO.writeMp3(mix!, to: dest) }
        return dest
    }

    static func safe(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return String(s.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) }).trimmingCharacters(in: .whitespaces)
    }
}
