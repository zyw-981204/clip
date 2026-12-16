import XCTest
@testable import Clip

/// Verifies that the local SQLite history database and its `-wal` sidecar
/// are restricted to owner-only permissions (`0600`).
final class HistoryStorePermissionsTests: XCTestCase {

    private func mode(_ path: String) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testDatabaseFileIsOwnerOnly() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("clip-perm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("history.sqlite").path
        let store = try HistoryStore(path: path)
        // 写一条，逼 SQLite 把 -wal 建出来
        _ = try store.insert(ClipItem(
            id: nil, content: "secret", contentHash: ClipItem.contentHash(of: "secret"),
            sourceBundleID: nil, sourceAppName: nil, createdAt: 1,
            pinned: false, byteSize: 6, truncated: false))
        HistoryStore.restrictPermissions(path: path)

        XCTAssertEqual(try mode(path), 0o600, "主库文件必须是 0600")
        if FileManager.default.fileExists(atPath: path + "-wal") {
            XCTAssertEqual(try mode(path + "-wal"), 0o600, "-wal 里有明文的近期写入，同样要 0600")
        }
    }
}
