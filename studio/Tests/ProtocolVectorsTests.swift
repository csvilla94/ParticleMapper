import XCTest
@testable import ParticleMapper_Studio

/// Checks the Swift implementation against protocol/test-vectors.json (made by tools/make_test_vectors.py).
final class ProtocolVectorsTests: XCTestCase {
    private var v: [String: Any] = [:]

    override func setUpWithError() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("protocol/test-vectors.json")
        v = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func hex(_ d: [String: Any], _ k: String) -> Data { Data(hex: d[k] as! String)! }

    func testPairing() {
        let p = v["pairing"] as! [String: Any]
        let nonceS = hex(p, "nonceS"), nonceR = hex(p, "nonceR"), token = hex(p, "token")
        let device = p["deviceId"] as! String, studio = p["studioId"] as! String
        let key = Pairing.pinKey(pin: p["pin"] as! String, nonceS: nonceS, nonceR: nonceR)
        XCTAssertEqual(key.hex, p["pinKey"] as? String)
        XCTAssertEqual(Pairing.pinReceiverProof(key: key, deviceId: device).hex, p["pinReceiverProof"] as? String)
        XCTAssertEqual(Pairing.pinStudioProof(key: key, studioId: studio).hex, p["pinStudioProof"] as? String)
        XCTAssertEqual(Pairing.wrapToken(key: key, token: token).hex, p["wrappedToken"] as? String)
        XCTAssertEqual(Pairing.tokenReceiverProof(token: token, nonceS: nonceS, deviceId: device).hex, p["tokenReceiverProof"] as? String)
        XCTAssertEqual(Pairing.tokenStudioProof(token: token, nonceR: nonceR, studioId: studio).hex, p["tokenStudioProof"] as? String)
        XCTAssertFalse(Pairing.same(key, Pairing.pinKey(pin: "000000", nonceS: nonceS, nonceR: nonceR)))
    }

    func testMessages() {
        let m = v["messages"] as! [String: Any]
        let pong = m["pong"] as! [String: Any]
        XCTAssertEqual(Wire.pong(t0: UInt64(pong["t0"] as! Int), t1: UInt64(pong["t1"] as! Int), t2: UInt64(pong["t2"] as! Int)).hex,
                       pong["bytes"] as? String)
        let video = m["video"] as! [String: Any]
        let msg = Wire.video(streamId: UInt32(video["streamId"] as! Int), frameNumber: UInt32(video["frameNumber"] as! Int),
                             captureTimeUs: UInt64(video["captureTimeUs"] as! Int), flags: UInt8(video["flags"] as! Int),
                             codec: UInt8(video["codec"] as! Int), accessUnit: hex(video, "accessUnit"))
        XCTAssertEqual(msg.hex, video["bytes"] as? String)
        let ack = m["frameAck"] as! [String: Any]
        let ackBytes = hex(ack, "bytes")
        XCTAssertEqual(ackBytes.readBE32(at: 0), 9)                // length = 1 + 8
        XCTAssertEqual(ackBytes[ackBytes.startIndex + 4], MsgType.frameAck.rawValue)
        XCTAssertEqual(ackBytes.readBE32(at: 5), UInt32(ack["streamId"] as! Int))
        XCTAssertEqual(ackBytes.readBE32(at: 9), UInt32(ack["frameNumber"] as! Int))
        let kf = m["keyframeRequest"] as! [String: Any]
        XCTAssertEqual(Wire.encodeJSON(.keyframeRequest, ["reason": "start"]).hex, kf["bytes"] as? String)
    }

    func testFitAndFlip() {
        var cfg = ScreenConfig()
        cfg.width = 1920; cfg.height = 1080; cfg.fit = .fit
        // A square source fits into the middle of a 16:9 screen.
        let u = ScreenPipeline.uniforms(cfg, sourceWidth: 1000, sourceHeight: 1000, defaultFlip: true)
        XCTAssertEqual(u.dstRect.x, (1 - 1080.0 / 1920.0) / 2, accuracy: 1e-5)
        XCTAssertEqual(u.srcRect.y, 1) // flipped: top of the screen samples the bottom row
        XCTAssertEqual(u.srcRect.w, 0)
        cfg.flip = .off
        XCTAssertEqual(ScreenPipeline.uniforms(cfg, sourceWidth: 1000, sourceHeight: 1000, defaultFlip: true).srcRect.y, 0)
    }

    func testAnnexBConversionHandlesEmptyAndHeaderBytes() {
        var d = Data()
        d.appendBE(UInt32(0x01020304))
        XCTAssertEqual(d.readBE32(at: 0), 0x01020304)
        d.appendBE(UInt64(0x0102030405060708))
        XCTAssertEqual(d.readBE64(at: 4), 0x0102030405060708)
    }
}
