import CoreML
import Foundation

/// Stem order used everywhere in the app (same as the Android app).
public let kStemNames = ["drums", "bass", "other", "vocals", "guitar", "piano"]
public let kStemLabels = ["鼓", "貝斯", "其他", "人聲", "吉他", "鋼琴"]

/// What the converter wrote next to the model (StemModel.json).
public struct ModelMeta: Codable {
    public var stems: [String]
    public var frames: Int
    public var n_fft: Int
    public var hop: Int
    public var channels: Int
    public var zero_dc: Bool
    public var sample_rate: Int
}

public enum SeparationError: LocalizedError {
    case cancelled
    case badModel(String)
    public var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消"
        case .badModel(let m): return "模型有問題：\(m)"
        }
    }
}

/// Stereo audio, non-interleaved, 44.1 kHz.
public struct StereoAudio {
    public var left: [Float]
    public var right: [Float]
    public var count: Int { left.count }
    public init(left: [Float], right: [Float]) {
        self.left = left
        self.right = right
    }
}

/// BS-RoFormer SW on Core ML. The network maps the STFT of one chunk to a complex
/// mask per stem; STFT, masking, iSTFT and the chunk overlap-add happen here.
public final class Separator {
    public let meta: ModelMeta
    let model: MLModel
    let stft: STFT
    /// chunk length in samples = (frames - 1) * hop (588800 = 13.35 s for the trained model)
    public var chunk: Int { (meta.frames - 1) * meta.hop }
    /// chunks overlap by this fraction (MSST uses 50 %)
    public var overlap: Double = 0.5

    /// - Parameters:
    ///   - modelURL: .mlpackage or compiled .mlmodelc
    ///   - computeUnits: .all (GPU + Neural Engine), .cpuAndGPU, .cpuOnly
    public init(modelURL: URL, meta: ModelMeta, computeUnits: MLComputeUnits = .all) throws {
        self.meta = meta
        let cfg = MLModelConfiguration()
        cfg.computeUnits = computeUnits
        var url = modelURL
        if url.pathExtension == "mlpackage" {
            url = try MLModel.compileModel(at: url)
        }
        model = try MLModel(contentsOf: url, configuration: cfg)
        stft = STFT(nFFT: meta.n_fft, hop: meta.hop)
        guard meta.channels == 2 else { throw SeparationError.badModel("需要立體聲模型") }
    }

    /// Compiles an .mlpackage once into `dir` and returns the .mlmodelc (reused next time).
    public static func compiledModel(_ package: URL, cacheDir dir: URL) throws -> URL {
        let attrs = try FileManager.default.attributesOfItem(atPath: package.appendingPathComponent("Manifest.json").path)
        let stamp = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let name = package.deletingPathExtension().lastPathComponent
        let dest = dir.appendingPathComponent("\(name)-\(stamp).mlmodelc")
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = try MLModel.compileModel(at: package)
        // drop older compiled versions
        for old in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent.hasPrefix("\(name)-") && old.pathExtension == "mlmodelc" {
            try? FileManager.default.removeItem(at: old)
        }
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    /// Separates `audio` into stems in app order (kStemNames prefix of the model's stems).
    /// `progress` is called with 0…1 after each chunk; `isCancelled` is polled between chunks.
    public func separate(_ audio: StereoAudio,
                         progress: (Double) -> Void = { _ in },
                         isCancelled: () -> Bool = { false }) throws -> [StereoAudio] {
        let n = audio.count
        let C = chunk
        let step = max(1, Int(Double(C) * (1 - overlap)))
        let fade = C / 10
        let S = meta.stems.count
        // model stem index for each app stem
        let order: [Int] = kStemNames.compactMap { meta.stems.firstIndex(of: $0) }
        guard order.count == S else { throw SeparationError.badModel("未知的軌道名稱 \(meta.stems)") }

        var outL = [[Float]](repeating: [Float](repeating: 0, count: n), count: S)
        var outR = outL
        var weight = [Float](repeating: 0, count: n)

        var starts: [Int] = []
        var s = 0
        repeat { starts.append(s); s += step } while s < n && starts.last! + C < n
        for (ci, start) in starts.enumerated() {
            if isCancelled() { throw SeparationError.cancelled }
            let len = min(C, n - start)
            var l = [Float](repeating: 0, count: C)
            var r = [Float](repeating: 0, count: C)
            audio.left.withUnsafeBufferPointer { p in l.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: p.baseAddress! + start, count: len) } }
            audio.right.withUnsafeBufferPointer { p in r.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: p.baseAddress! + start, count: len) } }

            let stems = try separateChunk(left: l, right: r)

            // Linear fades at chunk edges, except at the very start and end of the song.
            let first = ci == 0
            let last = ci == starts.count - 1
            for i in 0..<len {
                var w: Float = 1
                if !first && i < fade { w = Float(i) / Float(fade) }
                if !last && i >= C - fade { w = min(w, Float(C - 1 - i) / Float(fade)) }
                w = max(w, 1e-4)
                weight[start + i] += w
                for k in 0..<S {
                    outL[k][start + i] += stems[order[k]].left[i] * w
                    outR[k][start + i] += stems[order[k]].right[i] * w
                }
            }
            progress(Double(ci + 1) / Double(starts.count))
        }
        var result: [StereoAudio] = []
        for k in 0..<S {
            var L = outL[k], R = outR[k]
            for i in 0..<n where weight[i] > 0 {
                L[i] /= weight[i]
                R[i] /= weight[i]
            }
            result.append(StereoAudio(left: L, right: R))
        }
        return result
    }

    /// One chunk of exactly `chunk` samples. Returns stems in the model's order.
    public func separateChunk(left: [Float], right: [Float]) throws -> [StereoAudio] {
        let T = meta.frames
        let B = stft.bins
        let F4 = B * 4
        let specL = stft.forward(left)
        let specR = stft.forward(right)
        precondition(stft.frames(for: left.count) == T, "chunk length does not match the model")

        let x = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: F4)], dataType: .float32)
        let xp = x.dataPointer.assumingMemoryBound(to: Float.self)
        for t in 0..<T {
            let row = xp + t * F4
            for f in 0..<B {
                let o = f * 4
                row[o] = specL.re[t * B + f]
                row[o + 1] = specL.im[t * B + f]
                row[o + 2] = specR.re[t * B + f]
                row[o + 3] = specR.im[t * B + f]
            }
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: x)]))
        guard let mask = out.featureValue(for: "mask")?.multiArrayValue else {
            throw SeparationError.badModel("沒有 mask 輸出")
        }
        let S = meta.stems.count
        guard mask.shape.count == 4, mask.shape[1].intValue == S, mask.shape[2].intValue == T, mask.shape[3].intValue == F4 else {
            throw SeparationError.badModel("mask 形狀 \(mask.shape)")
        }
        let st = mask.strides.map { $0.intValue }
        let read: (Int) -> Float
        switch mask.dataType {
        case .float32:
            let p = mask.dataPointer.assumingMemoryBound(to: Float.self)
            read = { p[$0] }
        case .float16:
            let p = mask.dataPointer.assumingMemoryBound(to: Float16.self)
            read = { Float(p[$0]) }
        case .double:
            let p = mask.dataPointer.assumingMemoryBound(to: Double.self)
            read = { Float(p[$0]) }
        default:
            throw SeparationError.badModel("mask 型別 \(mask.dataType.rawValue)")
        }

        var stems: [StereoAudio] = []
        var yLr = [Float](repeating: 0, count: T * B), yLi = yLr, yRr = yLr, yRi = yLr
        for k in 0..<S {
            for t in 0..<T {
                let base = k * st[1] + t * st[2]
                for f in 0..<B {
                    let o = base + f * 4 * st[3]
                    let i = t * B + f
                    let mLr = read(o), mLi = read(o + st[3]), mRr = read(o + 2 * st[3]), mRi = read(o + 3 * st[3])
                    let xLr = specL.re[i], xLi = specL.im[i], xRr = specR.re[i], xRi = specR.im[i]
                    yLr[i] = xLr * mLr - xLi * mLi
                    yLi[i] = xLr * mLi + xLi * mLr
                    yRr[i] = xRr * mRr - xRi * mRi
                    yRi[i] = xRr * mRi + xRi * mRr
                }
                if meta.zero_dc {
                    yLr[t * B] = 0; yLi[t * B] = 0; yRr[t * B] = 0; yRi[t * B] = 0
                }
            }
            let l = stft.inverse(re: yLr, im: yLi, frames: T, length: left.count)
            let r = stft.inverse(re: yRr, im: yRi, frames: T, length: left.count)
            stems.append(StereoAudio(left: l, right: r))
        }
        return stems
    }
}
