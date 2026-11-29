import XCTest
@testable import StemCore

final class STFTTests: XCTestCase {
    func testRoundTrip() {
        let stft = STFT(nFFT: 2048, hop: 512)
        let n = 44100
        var x = [Float](repeating: 0, count: n)
        var seed: UInt64 = 1
        for i in 0..<n {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            x[i] = Float(Int64(bitPattern: seed >> 11) % 2000) / 10000
        }
        let s = stft.forward(x)
        let T = stft.frames(for: n)
        let y = stft.inverse(re: s.re, im: s.im, frames: T, length: n)
        var maxErr: Float = 0
        for i in 0..<n { maxErr = max(maxErr, abs(x[i] - y[i])) }
        XCTAssertLessThan(maxErr, 1e-4)
    }

    /// A sine exactly on bin k with amplitude A has |X[k]| = A * sum(hann) / 2 = A * N / 4.
    func testForwardScale() {
        let N = 2048
        let stft = STFT(nFFT: N, hop: 512)
        let k = 64
        let A: Float = 0.5
        let x = (0..<(N * 4)).map { A * sin(2 * Float.pi * Float(k) * Float($0) / Float(N)) }
        let s = stft.forward(x)
        let t = 4  // a frame away from the edges
        let B = stft.bins
        let mag = hypot(s.re[t * B + k], s.im[t * B + k])
        XCTAssertEqual(mag, A * Float(N) / 4, accuracy: A * Float(N) / 4 * 1e-3)
    }

    func testMp3Writes() throws {
        let n = 44100
        let a = StereoAudio(left: (0..<n).map { 0.3 * sin(Float($0) * 0.05) }, right: (0..<n).map { 0.3 * sin(Float($0) * 0.07) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t.mp3")
        try AudioIO.writeMp3(a, to: url)
        let back = try AudioIO.decode(url)
        XCTAssertGreaterThan(back.count, n / 2)
    }

    func testWavRoundTrip() throws {
        let n = 1000
        let a = StereoAudio(left: (0..<n).map { Float($0) / Float(n) - 0.5 }, right: (0..<n).map { 0.5 - Float($0) / Float(n) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t.wav")
        try AudioIO.writeWav(a, to: url)
        let b = try AudioIO.decode(url)
        XCTAssertEqual(b.count, n)
        XCTAssertEqual(b.left[500], a.left[500], accuracy: 1e-3)
        XCTAssertEqual(b.right[10], a.right[10], accuracy: 1e-3)
    }
}
