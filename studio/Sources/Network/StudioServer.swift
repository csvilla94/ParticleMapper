import Foundation
import Network

/// Listens for receivers on TCP (47800, or any free port if taken) and advertises the studio
/// with Bonjour as `_pmstudio._tcp` (docs/PROTOCOL.md §1).
final class StudioServer: @unchecked Sendable {
    let port = LockBox<UInt16?>(nil)
    let status = LockBox("Starting…")
    var onConnection: ((NWConnection) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pm.server")
    private let name: String
    private let studioId: String

    init(name: String, studioId: String) {
        self.name = name
        self.studioId = studioId
    }

    func start() { start(on: NWEndpoint.Port(rawValue: Wire.defaultPort)!) }

    private func start(on requested: NWEndpoint.Port) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo
        let l: NWListener
        do {
            l = try NWListener(using: params, on: requested)
        } catch {
            status.set("Cannot listen: \(error)")
            return
        }
        l.service = NWListener.Service(name: name, type: Wire.serviceType, domain: nil, txtRecord: txtRecord())
        l.newConnectionHandler = { [weak self] c in self?.onConnection?(c) }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self else { return }
            switch st {
            case .ready:
                let p = l?.port?.rawValue
                self.port.set(p)
                self.status.set("Listening on port \(p.map(String.init) ?? "?")")
                Log.net.info("listening on \(p ?? 0)")
            case .failed(let error):
                Log.net.error("listener failed: \(error.localizedDescription)")
                l?.cancel()
                if requested != .any, case .posix(let code) = error, code == .EADDRINUSE {
                    self.status.set("Port \(requested) busy, using another")
                    self.queue.async { self.start(on: .any) }
                } else {
                    self.status.set("Network error: \(error)")
                }
            case .waiting(let error):
                self.status.set("Waiting for network: \(error)")
            default:
                break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    /// DNS-SD TXT record: length-prefixed "key=value" strings.
    private func txtRecord() -> Data {
        var d = Data()
        for (k, v) in [("id", studioId), ("v", "\(Wire.protocolVersion)"), ("name", name)] {
            let entry = Data("\(k)=\(v)".utf8.prefix(255))
            d.append(UInt8(entry.count))
            d.append(entry)
        }
        return d
    }
}
