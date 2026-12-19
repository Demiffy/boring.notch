import CoreVideo
import XCTest
@testable import boringNotch

final class LiveViewTests: XCTestCase {
    func testScrollsMergeButKeepTheirPlaceAmongClicks() {
        let merged = MacReporter.mergingScrolls([
            ["type": "scroll", "x": 0.1, "dx": 1.0, "dy": 10.0],
            ["type": "scroll", "x": 0.2, "dx": 2.0, "dy": -4.0],
            ["type": "click", "x": 0.5],
            ["type": "scroll", "x": 0.3, "dx": 0.0, "dy": 5.0],
        ])
        XCTAssertEqual(merged.map { $0["type"] as? String }, ["scroll", "click", "scroll"])
        XCTAssertEqual(merged[0]["dy"] as? Double, 6)
        XCTAssertEqual(merged[0]["dx"] as? Double, 3)
        XCTAssertEqual(merged[0]["x"] as? Double, 0.2)
    }

    func testPaceDropsWhenFramesQueueAndRecovers() {
        var pace = ViewPace()
        var now = Date()
        func step(_ delay: TimeInterval) { now += 1.1; _ = pace.acknowledged(after: delay, now: now) }
        step(0.1)
        let start = pace.bitrate
        for _ in 0..<3 { step(0.6) }
        let slowed = pace.bitrate
        XCTAssertLessThan(slowed, start / 2)
        for _ in 0..<50 { step(5) }
        XCTAssertEqual(pace.bitrate, ViewPace.range.lowerBound)
        for _ in 0..<60 { step(0.1) }
        XCTAssertEqual(pace.bitrate, ViewPace.range.upperBound)
    }

    func testEncoderEmitsStandaloneKeyframesThenSmallFrames() throws {
        let encoder = try XCTUnwrap(H264Encoder(width: 640, height: 400, bitrate: 2_000_000))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 400, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pixels = try XCTUnwrap(buffer)
        for wantsKey in [true, false, true] {
            let done = expectation(description: "encoded")
            encoder.encode(pixels, keyframe: wantsKey) { frame in
                XCTAssertEqual(frame.map { Array($0.prefix(6)) }, [0x56, wantsKey ? 1 : 0, 0, 0, 0, 1])
                if wantsKey { XCTAssertEqual(frame.map { $0[6] & 0x1f }, 7, "starts with the SPS") }
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }
    }

    func testReceivedFilesStayInDownloadsAndNeverOverwrite() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func name(_ input: String) -> String {
            let url = DemiffyClient.freeURL(in: folder, named: input)
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL.path, folder.standardizedFileURL.path)
            return url.lastPathComponent
        }
        XCTAssertEqual(name("../../.zshrc"), "-..-.zshrc")
        XCTAssertEqual(name(".hidden"), "hidden")
        XCTAssertEqual(name(".."), "File")
        try Data().write(to: folder.appendingPathComponent("účet.pdf"))
        XCTAssertEqual(name("účet.pdf"), "účet 2.pdf")
    }
}
