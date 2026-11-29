import CoreML
import Foundation
import StemCore

// stemsep — command-line separator.
//
//   stemsep --model StemModel.mlpackage --meta StemModel.json --input song.mp3 --out dir [--compute all|gpu|cpu]
//   stemsep --model VerifyModel.mlpackage --meta VerifyModel.json --fixtures dir   (CI: compare with PyTorch)

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func readRawStereo(_ url: URL) throws -> StereoAudio {
    let d = try Data(contentsOf: url)
    let f = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let n = f.count / 2
    return StereoAudio(left: (0..<n).map { f[2 * $0] }, right: (0..<n).map { f[2 * $0 + 1] })
}

guard let modelPath = arg("--model"), let metaPath = arg("--meta") else {
    fail("usage: stemsep --model M.mlpackage --meta M.json (--input file --out dir | --fixtures dir) [--compute all|gpu|cpu]")
}
let units: MLComputeUnits
switch arg("--compute") ?? "all" {
case "cpu": units = .cpuOnly
case "gpu": units = .cpuAndGPU
case "ane": units = .cpuAndNeuralEngine
default: units = .all
}

do {
    let meta = try JSONDecoder().decode(ModelMeta.self, from: Data(contentsOf: URL(fileURLWithPath: metaPath)))
    var t0 = Date()
    let sep = try Separator(modelURL: URL(fileURLWithPath: modelPath), meta: meta, computeUnits: units)
    print(String(format: "model loaded in %.1f s (chunk %d samples)", Date().timeIntervalSince(t0), sep.chunk))

    if let fx = arg("--fixtures") {
        let dir = URL(fileURLWithPath: fx)
        let input = try readRawStereo(dir.appendingPathComponent("input_f32le_stereo.raw"))
        guard input.count == sep.chunk else { fail("fixture length \(input.count) != chunk \(sep.chunk)") }
        t0 = Date()
        let stems = try sep.separate(input)
        print(String(format: "separated %.2f s of audio in %.2f s", Double(input.count) / 44100, Date().timeIntervalSince(t0)))
        var worst = Double.infinity
        for (i, name) in kStemNames.prefix(stems.count).enumerated() {
            let ref = try readRawStereo(dir.appendingPathComponent("ref_\(name)_f32le_stereo.raw"))
            var sig = 0.0, err = 0.0
            for k in 0..<ref.count {
                sig += Double(ref.left[k] * ref.left[k] + ref.right[k] * ref.right[k])
                let dl = Double(stems[i].left[k] - ref.left[k]), dr = Double(stems[i].right[k] - ref.right[k])
                err += dl * dl + dr * dr
            }
            let snr = 10 * log10(sig / max(err, 1e-30))
            worst = min(worst, snr)
            print(String(format: "  %@: SNR vs PyTorch %.1f dB", name, snr))
        }
        // fp16 Core ML vs fp32 PyTorch: ~30–40 dB is expected; a pipeline bug gives < 10 dB.
        if worst < 20 { fail(String(format: "MISMATCH: worst SNR %.1f dB", worst)) }
        print("OK")
    } else if let input = arg("--input"), let out = arg("--out") {
        t0 = Date()
        let audio = try AudioIO.decode(URL(fileURLWithPath: input))
        print(String(format: "decoded %.1f s in %.1f s", Double(audio.count) / 44100, Date().timeIntervalSince(t0)))
        t0 = Date()
        let stems = try sep.separate(audio) { p in
            print(String(format: "\r  %3.0f%%", p * 100), terminator: "")
            fflush(stdout)
        }
        let secs = Date().timeIntervalSince(t0)
        print(String(format: "\nseparated in %.1f s (%.2fx realtime)", secs, Double(audio.count) / 44100 / secs))
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, s) in stems.enumerated() {
            try AudioIO.writeWav(s, to: dir.appendingPathComponent("\(kStemNames[i]).wav"))
        }
        print("wrote \(stems.count) stems to \(out)")
    } else {
        fail("need --fixtures or --input/--out")
    }
} catch {
    fail("error: \(error.localizedDescription)")
}
