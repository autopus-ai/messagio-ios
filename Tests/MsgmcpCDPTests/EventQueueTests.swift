import XCTest
@testable import MsgmcpCDP

final class EventQueueTests: XCTestCase {
    private var directory: URL!
    private var storage: FileQueueStorage!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("msgmcp-queue-\(UUID().uuidString)")
        storage = FileQueueStorage(directory: directory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func event(_ n: Int) -> QueuedEvent {
        QueuedEvent(item: ["type": "track", "event_id": .string("id-\(n)"), "event": "signup"])
    }

    func testPersistedQueueSurvivesANewInstanceInOrder() async throws {
        let first = EventQueue(storage: storage, maxItems: 500)
        await first.enablePersistence()
        await first.append(event(1))
        await first.append(event(2))
        let text = try String(contentsOf: storage.fileURL, encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").count, 2, "one JSON object per line")

        let second = EventQueue(storage: storage, maxItems: 500)
        await second.append(event(3))
        await second.enablePersistence()
        let ids = await second.snapshot().map(\.id)
        XCTAssertEqual(ids, ["id-1", "id-2", "id-3"], "stored items come before ones gathered in memory")
    }

    func testQueueFileIsExcludedFromBackup() async throws {
        let queue = EventQueue(storage: storage, maxItems: 500)
        await queue.enablePersistence()
        await queue.append(event(1))
        let values = try storage.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let dirValues = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)
    }

    func testMemoryOnlyQueueNeverTouchesDisk() async {
        let queue = EventQueue(storage: storage, maxItems: 500)
        await queue.append(event(1))
        let count = await queue.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.fileURL.path))
    }

    func testCapDropsOldestItems() async {
        let queue = EventQueue(storage: nil, maxItems: 500)
        var dropped = 0
        for n in 0..<501 { dropped += await queue.append(event(n)) }
        let ids = await queue.snapshot().map(\.id)
        XCTAssertEqual(dropped, 1)
        XCTAssertEqual(ids.count, 500)
        XCTAssertEqual(ids.first, "id-1")
        XCTAssertEqual(ids.last, "id-500")
    }

    func testCorruptLineIsSkipped() async throws {
        try storage.write(Data("{\"item\":{\"event_id\":\"a\"},\"tokenRetried\":false}\nnot json\n".utf8))
        let queue = EventQueue(storage: storage, maxItems: 500)
        await queue.enablePersistence()
        let ids = await queue.snapshot().map(\.id)
        XCTAssertEqual(ids, ["a"])
    }

    func testClearRemovesTheFile() async {
        let queue = EventQueue(storage: storage, maxItems: 500)
        await queue.enablePersistence()
        await queue.append(event(1))
        await queue.clear(stopPersisting: true)
        await queue.append(event(2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.fileURL.path))
    }
}
