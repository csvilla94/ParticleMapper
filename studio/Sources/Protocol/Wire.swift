import Foundation

/// PMRP/1 message types (docs/PROTOCOL.md §2).
enum MsgType: UInt8 {
    case hello = 0x01
    case challenge = 0x02
    case auth = 0x03
    case authResult = 0x04
    case streamStart = 0x10
    case streamStop = 0x11
    case video = 0x12
    case keyframeRequest = 0x13
    case frameAck = 0x14
    case ping = 0x20
    case pong = 0x21
    case stats = 0x30
    case command = 0x40
    case info = 0x41
    case bye = 0x7F
}

enum Wire {
    static let protocolVersion = 1
    static let defaultPort: UInt16 = 47800
    static let serviceType = "_pmstudio._tcp"
    static let maxMessage = 16 * 1024 * 1024
    static let videoHeaderSize = 20

    static let flagKeyframe: UInt8 = 0x01
    static let flagParameterSets: UInt8 = 0x02
    static let codecH264: UInt8 = 1
    static let codecHEVC: UInt8 = 2

    static func encode(_ type: MsgType, _ payload: Data = Data()) -> Data {
        var d = Data(capacity: 5 + payload.count)
        d.appendBE(UInt32(1 + payload.count))
        d.append(type.rawValue)
        d.append(payload)
        return d
    }

    static func encodeJSON(_ type: MsgType, _ object: [String: Any]) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return encode(type, payload)
    }

    static func parseJSON(_ payload: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }

    static func pong(t0: UInt64, t1: UInt64, t2: UInt64) -> Data {
        var p = Data(capacity: 24)
        p.appendBE(t0); p.appendBE(t1); p.appendBE(t2)
        return encode(.pong, p)
    }

    /// One whole VIDEO message: header + Annex-B access unit, built with a single allocation.
    static func video(streamId: UInt32, frameNumber: UInt32, captureTimeUs: UInt64, flags: UInt8,
                      codec: UInt8, accessUnit: Data) -> Data {
        var d = Data(capacity: 5 + videoHeaderSize + accessUnit.count)
        d.appendBE(UInt32(1 + videoHeaderSize + accessUnit.count))
        d.append(MsgType.video.rawValue)
        d.appendBE(streamId)
        d.appendBE(frameNumber)
        d.appendBE(captureTimeUs)
        d.append(flags)
        d.append(codec)
        d.appendBE(UInt16(0))
        d.append(accessUnit)
        return d
    }
}
