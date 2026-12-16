import XCTest
import AppKit
import GRDB
@testable import Clip

@MainActor
final class ClipContentTests: XCTestCase {
    func testTextAndImageUseSameLocalResolverAndInternalPasteboardMarker() throws {
        let store = try HistoryStore.inMemory(), fixture = try SyncGolden.load()
        let text = SyncTests.text("synthetic copy text")
        let bytes = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(fixture.records[1].envelope.imageBase64)))
        let id = try store.insertImage(bytes: bytes, mimeType: "image/png", sourceBundleID: nil, sourceAppName: nil, now: 1700000000)
        let image = try XCTUnwrap(store.itemByID(id))
        let pb = NSPasteboard(name: NSPasteboard.Name("clip.test." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        try ClipContent.resolve(text, store: store).write(to: pb)
        XCTAssertEqual(pb.string(forType: .string), text.content)
        XCTAssertEqual(pb.string(forType: PrivacyFilter.internalUTI), "1")
        try ClipContent.resolve(image, store: store).write(to: pb)
        XCTAssertEqual(pb.data(forType: .png), bytes)
        XCTAssertEqual(pb.string(forType: PrivacyFilter.internalUTI), "1")
        XCTAssertNil(pb.string(forType: .string))
    }

    func testUnavailableImageFailsBeforeReplacingPasteboard() throws {
        let store = try HistoryStore.inMemory()
        let id = try store.insertLazyBlob(blobHmac: "a", byteSize: 10, now: 1)
        let image = ClipItem(content: "", contentHash: "a", createdAt: 1, pinned: false, byteSize: 10,
                             truncated: false, kind: .image, blobID: id, mimeType: "image/png")
        let pb = NSPasteboard(name: NSPasteboard.Name("clip.test." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        pb.setString("keep existing synthetic data", forType: .string)
        XCTAssertThrowsError(try ClipContent.resolve(image, store: store).write(to: pb))
        XCTAssertEqual(pb.string(forType: .string), "keep existing synthetic data")
        XCTAssertNil(PasteInjector.pasteboardType(forMime: "application/unknown"))
    }

    func testHistoryStoreBacksUpLegacyDatabaseBeforeMigration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("legacy.sqlite").path
        do {
            let q = try DatabaseQueue(path: path); var migrations = DatabaseMigrator(); Migrations.register(&migrations)
            try migrations.migrate(q, upTo: "v3")
            try q.write { db in _ = try HistoryStore._insert(db, item: SyncTests.text("synthetic legacy")) }
        }
        let history = try HistoryStore(path: path)
        XCTAssertEqual(try history.listRecent().count, 1)
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".pre-sync-") && $0.hasSuffix(".sqlite") }
        XCTAssertEqual(backups.count, 1)
        let backup = try DatabaseQueue(path: dir.appendingPathComponent(XCTUnwrap(backups.first)).path)
        try backup.read { db in
            XCTAssertFalse(try db.tableExists("sync_profiles"))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT content FROM items"), "synthetic legacy")
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
        }
    }
}
