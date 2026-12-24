import XCTest

@testable import Tethercam

/// Decodes and re-encodes every golden vector shared with the Windows tests.
final class WireTests: XCTestCase {
    private func vectors() throws -> [String: Data] {
        let url = try XCTUnwrap(Bundle(for: WireTests.self).url(forResource: "v1", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        var out: [String: Data] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") && !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let hex = parts[1].filter(\.isHexDigit)
            var data = Data()
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                data.append(UInt8(hex[i..<j], radix: 16)!)
                i = j
            }
            out[String(parts[0])] = data
        }
        return out
    }

    private func decodeOne(_ frame: Data) throws -> Message {
        var parser = StreamParser()
        parser.feed(frame)
        guard case .message(let m) = parser.next() else {
            XCTFail("vector did not decode")
            throw NSError(domain: "WireTests", code: 1)
        }
        return m
    }

    func testAllVectorsRoundTrip() throws {
        let v = try vectors()
        XCTAssertEqual(v.count, 21)
        for (name, bytes) in v {
            let m = try decodeOne(bytes)
            XCTAssertEqual(m.encoded(), bytes, name)
        }
    }

    func testDecodedValues() throws {
        let v = try vectors()
        guard case let .setFormat(w, h, fps, _, _) = try decodeOne(v["set_format_1080p30"]!) else { return XCTFail() }
        XCTAssertEqual([w, h, fps], [1920, 1080, 30])
        guard case let .caps(cameras, _) = try decodeOne(v["caps_one_camera"]!) else { return XCTFail() }
        XCTAssertEqual(cameras.first?.formats.first, VideoFormat(width: 1920, height: 1080, maxFps: 60))
        guard case let .videoFrame(pts, key, data) = try decodeOne(v["video_frame_idr"]!) else { return XCTFail() }
        XCTAssertEqual(pts, 1_000_000)
        XCTAssertTrue(key)
        XCTAssertEqual([UInt8](data), [0, 0, 0, 1, 0x65, 0x88])
        guard case let .wifiPair(hostId, key, name) = try decodeOne(v["wifi_pair"]!) else { return XCTFail() }
        XCTAssertEqual(hostId.count, 16)
        XCTAssertEqual(key.last, 31)
        XCTAssertEqual(name, "P")
        guard case let .wifiPaired(status, deviceId, phone, port, address) = try decodeOne(v["wifi_paired"]!) else { return XCTFail() }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(deviceId.first, 0xFF)
        XCTAssertEqual(phone, "I")
        XCTAssertEqual(port, Wire.wifiPort)
        XCTAssertEqual(address, "10.1")
    }

    func testQualityPresetsAndValidation() throws {
        let formats = [VideoFormat(width: 1920, height: 1080, maxFps: 60),
                       VideoFormat(width: 3840, height: 2160, maxFps: 30)]
        XCTAssertTrue(CaptureQuality.auto.isSupported(by: []))
        XCTAssertTrue(CaptureQuality.hd60.isSupported(by: formats))
        XCTAssertTrue(CaptureQuality.uhd30.isSupported(by: formats))
        XCTAssertFalse(CaptureQuality.uhd60.isSupported(by: formats))
        for quality in CaptureQuality.allCases {
            XCTAssertEqual(try decodeOne(Message.setQuality(quality).encoded()), .setQuality(quality))
        }
        XCTAssertNil(Message.decode(type: 0x16, payload: Data()))
        XCTAssertEqual(Message.decode(type: 0x16, payload: Data([5])), .unknown(type: 0x16))  // newer preset: ignored
    }

    func testCameraControlsRoundTrip() throws {
        var controls = CameraControls()
        controls.manual.manualExposure = true
        controls.manual.flickerHz = 60
        controls.manual.ev = -0.3
        controls.blurMode = 2
        XCTAssertEqual(try decodeOne(Message.cameraControls(controls).encoded()), .cameraControls(controls))
        XCTAssertEqual(try decodeOne(Message.focusPoint(x: 123, y: 456).encoded()), .focusPoint(x: 123, y: 456))
    }

    func testParserRejectsBadMagic() {
        var parser = StreamParser()
        parser.feed(Data([0x58, 0x43, 0x41, 0x4D, 1, 1, 0, 0, 0, 0, 0, 0]))
        guard case .fatal = parser.next() else { return XCTFail() }
    }

    func testAvccToAnnexB() {
        let avcc = Data([0, 0, 0, 2, 0x41, 7, 0, 0, 0, 1, 0x06])
        XCTAssertEqual([UInt8](AnnexB.fromAVCC(avcc)), [0, 0, 0, 1, 0x41, 7, 0, 0, 0, 1, 0x06])
    }

    func testFrameGate() {
        let gate = FrameGate()
        XCTAssertTrue(gate.admit(ptsUs: 0, nowUs: 0))
        gate.acknowledge(ptsUs: 0)
        XCTAssertTrue(gate.admit(ptsUs: 1_000_000, nowUs: 1_000_000))
        XCTAssertTrue(gate.admit(ptsUs: 1_016_000, nowUs: 1_016_000))
        // Still inside the encoder: its latency alone never skips frames.
        XCTAssertTrue(gate.admit(ptsUs: 1_200_000, nowUs: 1_200_000))
        gate.sent(ptsUs: 1_000_000, nowUs: 1_210_000)
        XCTAssertTrue(gate.admit(ptsUs: 1_250_000, nowUs: 1_250_000))
        XCTAssertFalse(gate.admit(ptsUs: 1_300_000, nowUs: 1_300_000))
        gate.acknowledge(ptsUs: 1_200_000)
        XCTAssertTrue(gate.admit(ptsUs: 1_316_000, nowUs: 1_316_000))
    }

    func testFrameGateBoundsFramesInTheEncoder() {
        let gate = FrameGate()
        gate.acknowledge(ptsUs: 0)
        for i in 1...FrameGate.maxEncoding { XCTAssertTrue(gate.admit(ptsUs: UInt64(i), nowUs: UInt64(i))) }
        XCTAssertFalse(gate.admit(ptsUs: 100, nowUs: 100))
        gate.sent(ptsUs: 1, nowUs: 101)
        XCTAssertTrue(gate.admit(ptsUs: 102, nowUs: 102))
        XCTAssertFalse(gate.admit(ptsUs: 103, nowUs: 103))
        gate.discard(ptsUs: 2)
        XCTAssertTrue(gate.admit(ptsUs: 104, nowUs: 104))
    }

    func testPipelineTiming() {
        let timing = PipelineTiming()
        timing.captured(ageUs: 30_000)
        timing.captured(ageUs: 40_000)
        timing.encoded(us: 20_000)
        timing.gated()
        XCTAssertEqual(timing.report(seconds: 1),
                       "camera 2.0 fps (0 late, 1 skipped for the PC), encoder 1.0 fps; "
                       + "ms avg/worst: camera 35/40, encode 20/20, capture to PC ack -")
        XCTAssertTrue(timing.report(seconds: 1).hasPrefix("camera 0.0 fps"))
    }

    func testBitrateTableMatchesWindows() {
        XCTAssertEqual(Double(Session.defaultBitrate(1920, 1080, 30)), 12000, accuracy: 100)
        XCTAssertEqual(Double(Session.defaultBitrate(3840, 2160, 30)), 40000, accuracy: 2500)
    }
}
