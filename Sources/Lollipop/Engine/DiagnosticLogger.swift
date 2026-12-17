import Foundation
import OSLog

/// Lightweight diagnostic logger writing both to macOS Unified Logging (`OSLog`)
/// and a rotating local file at `~/Library/Logs/Lollipop/lollipop.log`.
/// Designed for low-volume, high-signal session, lifecycle, and media diagnostics.
final class DiagnosticLogger: Sendable {
    static let shared = DiagnosticLogger()

    static let logDirectoryURL: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return base
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Lollipop", isDirectory: true)
    }()

    static let logFileURL: URL = logDirectoryURL.appendingPathComponent("lollipop.log")
    private static let previousLogFileURL: URL = logDirectoryURL.appendingPathComponent("lollipop.previous.log")
    private static let maxLogBytes: UInt64 = 2 * 1024 * 1024 // 2 MB

    private let osLogger = Logger(subsystem: "com.lollipop", category: "Diagnostics")
    private let queue = DispatchQueue(label: "com.lollipop.diagnostic.logger", qos: .utility)

    private init() {}

    func info(_ category: String, _ message: String) {
        osLogger.notice("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine(level: "INFO", category: category, message: message)
    }

    func warning(_ category: String, _ message: String) {
        osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine(level: "WARN", category: category, message: message)
    }

    func error(_ category: String, _ message: String) {
        osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine(level: "ERROR", category: category, message: message)
    }

    private func appendLine(level: String, category: String, message: String) {
        let timestamp = Self.isoTimestamp()
        let pid = ProcessInfo.processInfo.processIdentifier
        let line = "\(timestamp) [pid:\(pid)] [\(level)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        queue.async {
            let fm = FileManager.default
            let dir = Self.logDirectoryURL
            let file = Self.logFileURL

            do {
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }

                if fm.fileExists(atPath: file.path),
                   let attrs = try? fm.attributesOfItem(atPath: file.path),
                   let size = attrs[.size] as? UInt64,
                   size >= Self.maxLogBytes {
                    try? fm.removeItem(at: Self.previousLogFileURL)
                    try? fm.moveItem(at: file, to: Self.previousLogFileURL)
                }

                if !fm.fileExists(atPath: file.path) {
                    fm.createFile(atPath: file.path, contents: data)
                } else {
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                }
            } catch {
                // Logging must never crash the app
            }
        }
    }

    private static func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
