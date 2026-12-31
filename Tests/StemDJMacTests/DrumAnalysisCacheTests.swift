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
        if version >= 2 { value["onsetSeconds"] = 1.25; value["reusedStems"] = true }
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
        let (folder, result) = try fixture(version: 5)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(result.seconds, 20)
        XCTAssertEqual(result.onsetSeconds, 1.25)
        XCTAssertEqual(result.reusedStems, true)
        XCTAssertTrue(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder))
    }

    func testRefreshPrefersNewestAudioAndFallsBackWithoutDeletingPriorCharts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var folders: [Int: URL] = [:]
        for version in [1, 2, 3, 4] {
            let (fixtureFolder, result) = try fixture(version: version)
            defer { try? FileManager.default.removeItem(at: fixtureFolder) }
            let folder = root.appendingPathComponent("drum-game/mdx23c-v\(version)-\(DrumAnalyzer.mdxRevision.prefix(8))-test-hash")
            try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixtureFolder, to: folder)
            try JSONEncoder().encode(result).write(to: folder.appendingPathComponent("result.json"))
            folders[version] = folder
        }
        let latest = DrumAnalyzer.reusableCache(directory: root, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash")
        XCTAssertEqual(latest?.result.version, 4)
        XCTAssertFalse(DrumAnalyzer.valid(latest!.result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: latest!.folder))
        try FileManager.default.removeItem(at: folders[4]!.appendingPathComponent("kick.wav"))
        let fallback = DrumAnalyzer.reusableCache(directory: root, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash")
        XCTAssertEqual(fallback?.result.version, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[4]!.appendingPathComponent("result.json").path))
    }

    func testMismatchedSourceOrMissingStemCannotBeReused() throws {
        let (folder, result) = try fixture(version: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "another-song", folder: folder, version: 1))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("kick.wav"))
        XCTAssertFalse(DrumAnalyzer.valid(result, engine: .mdx23c, revision: DrumAnalyzer.mdxRevision, hash: "test-hash", folder: folder, version: 1))
    }
}
