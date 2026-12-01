import Foundation
import os

/// An `os_log` sink for the host transcript.
public enum TranscriptLog {
    public static func sink(subsystem: String, category: String = "transcript") -> @Sendable (String) -> Void {
        let logger = os.Logger(subsystem: subsystem, category: category)
        return { line in logger.log("\(line, privacy: .public)") }
    }
}

public extension TranscriptLog {
    /// A plain-text sink, for the lines that must survive a flow the app has
    /// not wired a logger into yet — setup and pairing, above all.
    static let fileCeiling = 8 * 1024 * 1024

    static func fileSink(at url: URL) -> @Sendable (String) -> Void {
        let queue = DispatchQueue(label: "PumpHostKit.transcript", qos: .utility)
        return { line in
            queue.async {
                let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
                guard let bytes = text.data(using: .utf8) else { return }
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    let end = (try? handle.seekToEnd()) ?? 0
                    if end > UInt64(Self.fileCeiling) {
                        // Keep the newest half, cut on a line boundary so the
                        // first line of the trimmed file is a whole one.
                        try? handle.seek(toOffset: end / 2)
                        var kept = (try? handle.readToEnd()) ?? Data()
                        if let newline = kept.firstIndex(of: 0x0A) {
                            kept = kept.suffix(from: kept.index(after: newline))
                        }
                        try? handle.truncate(atOffset: 0)
                        try? handle.seek(toOffset: 0)
                        try? handle.write(contentsOf: kept)
                    }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: bytes)
                } else {
                    try? bytes.write(to: url)
                }
            }
        }
    }
}
