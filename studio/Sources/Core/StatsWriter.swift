import Foundation

/// Writes Studio's live figures once a second so tools (and Claude, over a shell) can read them
/// without the UI: `stats.json` holds the latest snapshot (replaced atomically), `stats.jsonl`
/// one snapshot per line, rotated to `stats.1.jsonl` at 5 MB. Both live next to project.json.
/// File work happens on its own queue, never on the main thread.
final class StatsWriter: @unchecked Sendable {
    private let latest: URL
    private let history: URL
    private let previous: URL
    private let queue = DispatchQueue(label: "pm.stats-writer", qos: .utility)
    private static let maxHistoryBytes: UInt64 = 5_000_000

    init(directory: URL) {
        latest = directory.appendingPathComponent("stats.json")
        history = directory.appendingPathComponent("stats.jsonl")
        previous = directory.appendingPathComponent("stats.1.jsonl")
    }

    func write(_ snapshot: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(snapshot),
              let pretty = try? JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys]),
              let line = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) else { return }
        queue.async { [self] in
            try? pretty.write(to: latest, options: .atomic)
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: history.path))?[.size] as? UInt64, size > Self.maxHistoryBytes {
                try? fm.removeItem(at: previous)
                try? fm.moveItem(at: history, to: previous)
            }
            if !fm.fileExists(atPath: history.path) { fm.createFile(atPath: history.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: history) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: line + Data([0x0A]))
            }
        }
    }
}
