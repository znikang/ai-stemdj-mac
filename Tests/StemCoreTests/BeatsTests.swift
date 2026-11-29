import XCTest
@testable import StemCore

final class BeatsTests: XCTestCase {
    /// Kick / snare / hats at 126 BPM: tempo within 0.5 BPM, beats within 10 ms.
    func testDrumLoop() {
        let sr = AudioIO.sampleRate
        let n = Int(sr * 30)
        var x = [Float](repeating: 0, count: n)
        var truth: [Double] = []
        var rng = SystemRandomNumberGenerator()
        let period = 60.0 / 126
        var k = 0
        var t = 0.5
        while t < 29.5 {
            truth.append(t)
            let s0 = Int(t * sr)
            for i in 0..<Int(0.2 * sr) where s0 + i < n {
                let tt = Double(i) / sr
                if k % 2 == 0 {
                    x[s0 + i] += Float(0.9 * exp(-tt * 18) * sin(2 * .pi * (55 + 60 * exp(-tt * 40)) * tt))
                } else {
                    x[s0 + i] += Float(0.5 * exp(-tt * 25)) * Float.random(in: -1...1, using: &rng)
                }
            }
            t += period
            k += 1
        }
        let audio = StereoAudio(left: x, right: x)
        guard let b = Beats.track(audio) else { return XCTFail("no beats") }
        XCTAssertEqual(b.bpm, 126, accuracy: 0.5)
        for tb in truth where tb > 2 && tb < 28 {
            let best = b.beats.map { abs($0 - tb) }.min() ?? 1
            XCTAssertLessThan(best, 0.01)
        }
    }
}
