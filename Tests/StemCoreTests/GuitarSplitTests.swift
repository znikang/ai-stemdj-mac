import XCTest
@testable import StemCore

final class GuitarSplitTests: XCTestCase {
    private func tone(_ f: Float, _ n: Int) -> [Float] {
        (0..<n).map { 0.3 * sinf(2 * .pi * f * Float($0) / 44100) }
    }
    private func energy(_ x: [Float]) -> Float { x.reduce(0) { $0 + $1 * $1 } }

    /// One guitar hard left, one mostly right: each comes out on its own, and the two
    /// add back up to the stem.
    func testTwoGuitarsPannedApart() throws {
        let n = 44100 * 3
        let a = tone(440, n), b = tone(659, n)
        let stem = StereoAudio(left: zip(a, b).map { $0 + 0.15 * $1 }, right: b)
        let r = try XCTUnwrap(GuitarSplit.split(stem).result)
        // guitar 1 ≈ a (left), guitar 2 ≈ b (both channels)
        let err1 = energy(zip(r.left.left, a).map { $0 - $1 }) / energy(a)
        XCTAssertLessThan(err1, 0.05)
        let err2 = energy(zip(r.right.right, b).map { $0 - $1 }) / energy(b)
        XCTAssertLessThan(err2, 0.05)
        XCTAssertLessThan(energy(r.left.right) / energy(b), 0.05)
        // nothing lost
        let sumErr = energy((0..<n).map { r.left.left[$0] + r.right.left[$0] - stem.left[$0] }) / energy(stem.left)
        XCTAssertLessThan(sumErr, 1e-4)
    }

    /// One guitar in the middle: not split.
    func testCentredGuitarIsNotSplit() {
        let a = tone(440, 44100 * 2)
        XCTAssertNil(GuitarSplit.split(StereoAudio(left: a, right: a)).result)
        XCTAssertNotNil(GuitarSplit.split(StereoAudio(left: a, right: a), force: true).result)
    }
}
