import Foundation

/// Log to stderr *and* a file, because a launchd-started app has nowhere to print.
///
/// Lines are stamped when they are logged but written by a background queue: a workspace switch logs
/// several, and none of them should make the user wait for the disk.
func log(_ message: String) {
    let now = Date()
    LogFile.queue.async { LogFile.write(message, at: now) }
}

enum LogFile {
    static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Pulsar.log")
    fileprivate static let queue = DispatchQueue(label: "com.devansh.pulsar.log", qos: .utility)
    private static let limit = 512 * 1024
    private static var handle: FileHandle?
    private static var size = 0

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// Wait for queued lines to reach the file. Call before exiting.
    static func flush() { queue.sync {} }

    fileprivate static func write(_ message: String, at date: Date) {
        let data = Data("\(stamp.string(from: date)) pulsar: \(message)\n".utf8)
        FileHandle.standardError.write(data)

        let files = FileManager.default
        // Keep one previous generation: deleting the log outright threw away the evidence just when
        // there was enough of it to matter.
        if size + data.count > limit {
            try? handle?.close()
            handle = nil
            let old = url.appendingPathExtension("1")
            try? files.removeItem(at: old)
            try? files.moveItem(at: url, to: old)
        }
        if handle == nil || !files.fileExists(atPath: url.path) {
            try? handle?.close()
            if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            size = Int((try? handle?.seekToEnd()) ?? 0)
        }
        try? handle?.write(contentsOf: data)
        size += data.count
    }
}
