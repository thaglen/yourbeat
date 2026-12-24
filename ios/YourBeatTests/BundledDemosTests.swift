import XCTest
import AVFoundation
@testable import YourBeat

/// The demo songs that ship with the app: every listed song has its 7 audio files, each readable and the right length.
final class BundledDemosTests: XCTestCase {
    func testDemosAreBundled() throws {
        let files = BundledDemos.directory.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
        try XCTSkipIf(files.isEmpty, "This build has no demo songs (see fetch-demos.sh)")
        let m = try XCTUnwrap(BundledDemos.manifest, "Demos/demos.json is missing from the app bundle")
        XCTAssertEqual(m.demos.count, 4)
        for e in m.demos {
            let id = BundledDemos.idPrefix + e.slug
            XCTAssertEqual(e.peaks.count, 800)
            for name in ["original"] + (0..<6).map({ "stem\($0)" }) {
                let u = try XCTUnwrap(BundledDemos.file(id, name), "\(e.slug)/\(name).m4a is missing")
                let f = try AVAudioFile(forReading: u)
                XCTAssertEqual(Double(f.length), Double(e.length), accuracy: 4096, "\(e.slug)/\(name) length")
            }
            XCTAssertEqual(Paths.stem(id, 0), BundledDemos.file(id, "stem0"))
            print("demo song \(e.slug): \(e.name), \(Int(Double(e.length) / kSampleRate)) s")
        }
    }
}
