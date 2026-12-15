import Foundation

/// Durable bytes for the event queue. Behind a protocol so tests point it at a temp directory.
public protocol QueueStorage: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func remove() throws
}

/// queue.jsonl inside an Application Support subdirectory. Analytics events are disposable
/// and may contain user data, so the file is excluded from iCloud/iTunes backups and, on iOS,
/// encrypted until the first unlock after boot (late enough to protect data at rest, early
/// enough that a background flush after a reboot can still read it).
public struct FileQueueStorage: QueueStorage {
    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("queue.jsonl") }

    public init(directory: URL) {
        self.directory = directory
    }

    public static func applicationSupport(subdirectory: String) -> FileQueueStorage {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return FileQueueStorage(directory: base.appendingPathComponent(subdirectory, isDirectory: true))
    }

    public func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try Data(contentsOf: fileURL)
    }

    public func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: fileURL, options: options)
        // An atomic write replaces the file, so the backup flag is re-applied after every write.
        try Self.excludeFromBackup(fileURL)
        try Self.excludeFromBackup(directory)
    }

    public func remove() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }
}
