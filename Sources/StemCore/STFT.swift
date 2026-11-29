import Accelerate
import Foundation

/// STFT / iSTFT matching `torch.stft(center=True, pad_mode="reflect", window=hann(periodic))`
/// and `torch.istft(...)` (not normalized, onesided), which is what BS-RoFormer uses.
/// Uses a complex DFT of size nFFT (unscaled forward, inverse scaled by 1/nFFT here).
public final class STFT {
    public let nFFT: Int
    public let hop: Int
    public var bins: Int { nFFT / 2 + 1 }
    let window: [Float]
    private let fwd: vDSP_DFT_Setup
    private let inv: vDSP_DFT_Setup

    public init(nFFT: Int = 2048, hop: Int = 512) {
        self.nFFT = nFFT
        self.hop = hop
        window = (0..<nFFT).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(nFFT)) }
        fwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFFT), .FORWARD)!
        inv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFFT), .INVERSE)!
    }

    deinit {
        vDSP_DFT_DestroySetup(fwd)
        vDSP_DFT_DestroySetup(inv)
    }

    /// Number of frames for a signal of `length` samples.
    public func frames(for length: Int) -> Int { 1 + length / hop }

    /// Forward STFT. Returns (re, im), each [frame][bin] flattened as frame * bins + bin.
    public func forward(_ x: [Float]) -> (re: [Float], im: [Float]) {
        let pad = nFFT / 2
        let n = x.count
        precondition(n > pad, "signal too short for reflect padding")
        // Reflect padding (like numpy/torch "reflect": edge sample not repeated).
        var xp = [Float](repeating: 0, count: n + 2 * pad)
        for i in 0..<pad { xp[i] = x[pad - i] }
        for i in 0..<n { xp[pad + i] = x[i] }
        for i in 0..<pad { xp[pad + n + i] = x[n - 2 - i] }

        let T = frames(for: n)
        let B = bins
        var re = [Float](repeating: 0, count: T * B)
        var im = [Float](repeating: 0, count: T * B)
        var ir = [Float](repeating: 0, count: nFFT)
        let ii = [Float](repeating: 0, count: nFFT)
        var or = [Float](repeating: 0, count: nFFT)
        var oi = [Float](repeating: 0, count: nFFT)
        xp.withUnsafeBufferPointer { xpp in
            for t in 0..<T {
                let base = xpp.baseAddress! + t * hop
                vDSP_vmul(base, 1, window, 1, &ir, 1, vDSP_Length(nFFT))
                vDSP_DFT_Execute(fwd, ir, ii, &or, &oi)
                re.withUnsafeMutableBufferPointer { r in
                    (r.baseAddress! + t * B).update(from: or, count: B)
                }
                im.withUnsafeMutableBufferPointer { m in
                    (m.baseAddress! + t * B).update(from: oi, count: B)
                }
            }
        }
        return (re, im)
    }

    /// Inverse STFT of T frames (re/im as from `forward`), cropped to `length` samples.
    public func inverse(re: [Float], im: [Float], frames T: Int, length: Int) -> [Float] {
        let B = bins
        let total = nFFT + hop * (T - 1)
        var out = [Float](repeating: 0, count: total)
        var wsum = [Float](repeating: 0, count: total)
        var fr = [Float](repeating: 0, count: nFFT)
        var fi = [Float](repeating: 0, count: nFFT)
        var or = [Float](repeating: 0, count: nFFT)
        var oi = [Float](repeating: 0, count: nFFT)
        var w2 = [Float](repeating: 0, count: nFFT)
        vDSP_vsq(window, 1, &w2, 1, vDSP_Length(nFFT))
        let scale = 1 / Float(nFFT)
        for t in 0..<T {
            // Hermitian-symmetric full spectrum from the one-sided one.
            for k in 0..<B {
                fr[k] = re[t * B + k]
                fi[k] = im[t * B + k]
            }
            fi[0] = 0
            fi[B - 1] = 0
            for k in 1..<(nFFT - B + 1) {
                fr[nFFT - k] = fr[k]
                fi[nFFT - k] = -fi[k]
            }
            vDSP_DFT_Execute(inv, fr, fi, &or, &oi)
            let off = t * hop
            for i in 0..<nFFT {
                out[off + i] += or[i] * scale * window[i]
                wsum[off + i] += w2[i]
            }
        }
        let pad = nFFT / 2
        var y = [Float](repeating: 0, count: length)
        for i in 0..<length {
            let j = pad + i
            guard j < total else { break }
            let w = wsum[j]
            y[i] = w > 1e-11 ? out[j] / w : out[j]
        }
        return y
    }
}
