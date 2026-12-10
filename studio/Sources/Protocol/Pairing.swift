import CryptoKit
import Foundation

/// Pairing MACs (docs/PROTOCOL.md §4), HMAC-SHA256.
enum Pairing {
    static func hmac(_ key: Data, _ parts: Data...) -> Data {
        var h = HMAC<SHA256>(key: SymmetricKey(data: key))
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    private static func a(_ s: String) -> Data { Data(s.utf8) }

    static func pinKey(pin: String, nonceS: Data, nonceR: Data) -> Data { hmac(a(pin), a("PM1-PIN"), nonceS, nonceR) }
    static func pinReceiverProof(key: Data, deviceId: String) -> Data { hmac(key, a("PM1-R"), a(deviceId)) }
    static func pinStudioProof(key: Data, studioId: String) -> Data { hmac(key, a("PM1-S"), a(studioId)) }

    static func wrapToken(key: Data, token: Data) -> Data {
        let pad = hmac(key, a("PM1-WRAP"))
        return Data(zip(token, pad).map { $0 ^ $1 })
    }

    static func tokenReceiverProof(token: Data, nonceS: Data, deviceId: String) -> Data {
        hmac(token, a("PM1-TOKEN"), nonceS, a(deviceId))
    }

    static func tokenStudioProof(token: Data, nonceR: Data, studioId: String) -> Data {
        hmac(token, a("PM1-TOKEN-S"), nonceR, a(studioId))
    }

    static func random32() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    /// Constant-time comparison.
    static func same(_ x: Data, _ y: Data) -> Bool {
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(x, y) { diff |= a ^ b }
        return diff == 0
    }
}

/// The studio's identity and the receivers it has paired with, in
/// ~/Library/Application Support/ParticleMapper/pairing.json (owner-only permissions).
/// Tokens are LAN pairing secrets; moving them to the Keychain is planned for Phase 6.
final class PairingStore: @unchecked Sendable {
    struct Contents: Codable {
        var studioId: String
        var tokens: [String: String] = [:]      // deviceId → hex token
        var names: [String: String] = [:]       // deviceId → last known name
        var models: [String: String] = [:]      // deviceId → manufacturer + model
    }

    private let url: URL
    private let box: LockBox<Contents>

    init(directory: URL) {
        url = directory.appendingPathComponent("pairing.json")
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Contents.self, from: $0) }
        box = LockBox(loaded ?? Contents(studioId: UUID().uuidString))
        save()
    }

    var studioId: String { box.get().studioId }
    var contents: Contents { box.get() }

    func token(for deviceId: String) -> Data? { box.get().tokens[deviceId].flatMap { Data(hex: $0) } }

    func save(token: Data, deviceId: String, name: String, model: String) {
        box.mutate {
            $0.tokens[deviceId] = token.hex
            $0.names[deviceId] = name
            $0.models[deviceId] = model
        }
        save()
    }

    func remember(name: String, deviceId: String) {
        box.mutate { $0.names[deviceId] = name }
        save()
    }

    func forget(deviceId: String) {
        box.mutate { $0.tokens[deviceId] = nil }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(box.get()) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.studio.error("pairing store save failed: \(error.localizedDescription)")
        }
    }
}
