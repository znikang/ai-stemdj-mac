import Accelerate
import Foundation

/// Two guitars out of the one guitar stem, by where they sit in the stereo mix. Songs
/// with two guitars nearly always pan them apart (double-tracked rhythm guitars hard
/// left and right, or lead on one side and rhythm on the other). No model: per STFT
/// bin, the part panned left goes to guitar 1 and the part panned right to guitar 2
/// (soft masks: the two always add back up to the stem); a bin in the middle is shared
/// half and half. A stem that is not clearly on both sides (one guitar, or both in the
/// middle) is not split.
public enum GuitarSplit {
    public struct Result {
        public var left: StereoAudio
        public var right: StereoAudio
        /// Share of the guitar's energy clearly on the quieter side (0…0.5).
        public var side: Float
    }

    /// Share of the energy that must sit clearly on each side to count as two guitars.
    public static let minSide: Float = 0.12

    /// The split, or nil when the stem is not two guitars apart (too little on one
    /// side; `force` splits anyway), and the share on the quieter side either way.
    public static func split(_ g: StereoAudio, force: Bool = false) -> (result: Result?, side: Float) {
        let n = g.count
        let stft = STFT(nFFT: 4096, hop: 1024)
        guard n > stft.nFFT else { return (nil, 0) }
        var L = stft.forward(g.left)
        var R = stft.forward(g.right)
        let count = L.re.count
        // How far left (+1) or right (-1) each bin is, from the two channels' magnitudes.
        var mask = [Float](repeating: 0.5, count: count)
        var leftE: Double = 0, rightE: Double = 0, total: Double = 0
        for i in 0..<count {
            let a = (L.re[i] * L.re[i] + L.im[i] * L.im[i]).squareRoot()
            let b = (R.re[i] * R.re[i] + R.im[i] * R.im[i]).squareRoot()
            let s = a + b
            guard s > 1e-7 else { continue }
            let d = (a - b) / s
            let e = Double(s * s)
            total += e
            if d > 0.35 { leftE += e } else if d < -0.35 { rightE += e }
            // fully one side past |d| = 0.4 (about 9.5 dB between the channels)
            mask[i] = 0.5 + 0.5 * max(-1, min(1, d / 0.4))
        }
        guard total > 0 else { return (nil, 0) }
        let side = Float(min(leftE, rightE) / total)
        guard side >= minSide || force else { return (nil, side) }
        // Guitar 1 = mask * stem, guitar 2 = stem - guitar 1 (both channels: the stereo image stays).
        let T = stft.frames(for: n)
        func part(_ X: inout (re: [Float], im: [Float])) -> ([Float], [Float]) {
            var re1 = [Float](repeating: 0, count: count)
            var im1 = [Float](repeating: 0, count: count)
            vDSP.multiply(X.re, mask, result: &re1)
            vDSP.multiply(X.im, mask, result: &im1)
            let one = stft.inverse(re: re1, im: im1, frames: T, length: n)
            X.re = vDSP.subtract(X.re, re1)
            X.im = vDSP.subtract(X.im, im1)
            re1 = []
            im1 = []
            let two = stft.inverse(re: X.re, im: X.im, frames: T, length: n)
            return (one, two)
        }
        let (l1, l2) = part(&L)
        L = ([], [])
        let (r1, r2) = part(&R)
        R = ([], [])
        return (Result(left: StereoAudio(left: l1, right: r1), right: StereoAudio(left: l2, right: r2), side: side), side)
    }
}
