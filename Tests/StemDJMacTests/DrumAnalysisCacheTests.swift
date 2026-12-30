import Foundation
import XCTest
import StemCore
@testable import StemDJMac

final class DrumAnalysisCacheTests: XCTestCase {
    private func fixture(version: Int) throws -> (URL, DrumAnalysisResult) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = ["kick", "snare", "toms", "hh", "ride", "crash"]
        for name in names { try Data().write(to: folder.appendingPathComponent(name + ".wav")) }
        var value: [String: Any] = ["version": version, "engine": "mdx23c", "revision": DrumAnalyzer.mdxRevision,
            "sourceSHA256": "test-hash", "duration": 10, "seconds": 20, "device": "cpu", "notes": [], "warnings": [],
            "stems": names.map { ["name": $0, "file": $0 + ".wav", "noteCount": 0] as [String: Any] }]
        if version == 2 { value["onsetSeconds"] = 1.25; value["reusedStems"] = true }
        let result = try JSONDecoder().decode(DrumAnalysisResult.self, from: JSONSerialization.data(withJSONObject: value))
        return (folder, result)
    }

    func testLegacyMetadataCanBeDecodedAndReusedButIsNotCurrentChart() throws {
        let (folder, result) = try fixture(version: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(result.onsetSeconds)
        XCTAssertNil(result.reusedStems)
        XCTAssertTrue(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder, version: 1))
        XCTAssertFalse(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder))
    }

    func testRefreshedChartPreservesSeparationTimeAndHasSeparateOnsetTime() throws {
        let (folder, result) = try fixture(version: 2)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(result.seconds, 20)
        XCTAssertEqual(result.onsetSeconds, 1.25)
        XCTAssertEqual(result.reusedStems, true)
        XCTAssertTrue(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder))
    }

    func testMismatchedSourceOrMissingStemCannotBeReused() throws {
        let (folder, result) = try fixture(version: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "another-song", folder: folder, version: 1))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("kick.wav"))
        XCTAssertFalse(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder, version: 1))
    }
}
