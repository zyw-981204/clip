import XCTest
import GRDB
@testable import Clip

struct SyncGolden: Decodable {
    struct Sample: Decodable { let envelope: SyncEnvelope; let record: SyncRecord }
    let password: String; let masterKeyHex: String; let profile: SyncProfile; let records: [Sample]
    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "golden-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

@MainActor
final class SyncTests: XCTestCase {
    func testGoldenNodeCryptoFixturesDecryptInSwift() throws {
        let f = try SyncGolden.load(), master = try f.profile.derive(password: f.password)
        XCTAssertEqual(master.map { String(format: "%02x", $0) }.joined(), f.masterKeyHex)
        let crypto = try f.profile.verify(masterKey: master)
        for sample in f.records { XCTAssertEqual(try sample.record.open(profile: f.profile, crypto: crypto), sample.envelope) }
        XCTAssertThrowsError(try f.profile.verify(masterKey: f.profile.derive(password: "definitely-wrong-password")))
    }

    func testFullPageDecryptionAndCursorAreAtomicAndRemoteImportsNeverUpload() throws {
        let f = try SyncGolden.load(), history = try HistoryStore.inMemory(), store = SyncStore(history: history)
        let crypto = try f.profile.verify(masterKey: f.profile.derive(password: f.password))
        try store.activate(f.profile, enabled: true)
        var records = f.records.map(\.record), corrupted = records[1]
        corrupted.ciphertext = Data(repeating: 1, count: 60).base64EncodedString(); records[1] = corrupted
        let bad = SyncPage(profileID: f.profile.profileID, records: records, nextCursor: "2", hasMore: false)
        XCTAssertThrowsError(try store.apply(bad, from: "0", profile: f.profile, crypto: crypto))
        XCTAssertEqual(try store.cursor(f.profile.profileID), "0"); XCTAssertEqual(try history.listRecent().count, 0)
        let good = SyncPage(profileID: f.profile.profileID, records: f.records.map(\.record), nextCursor: "2", hasMore: false)
        try store.apply(good, from: "0", profile: f.profile, crypto: crypto)
        XCTAssertEqual(try store.cursor(f.profile.profileID), "2"); XCTAssertEqual(try history.listRecent().count, 2)
        XCTAssertEqual(try store.counts(f.profile.profileID).pending, 0)
        let image = try XCTUnwrap(history.itemByContentHash(f.records[1].envelope.contentHash))
        let bytes = try XCTUnwrap(history.blob(id: XCTUnwrap(image.blobID)))
        XCTAssertEqual(ClipItem.contentHash(of: bytes), f.records[1].envelope.contentHash)
        XCTAssertEqual(try history.blobInfo(id: XCTUnwrap(image.blobID))?.sha, image.contentHash)
        XCTAssertThrowsError(try store.apply(good, from: "0", profile: f.profile, crypto: crypto))
    }

    func testLocalMutationsAndOutboxShareATransactionAndUnknownKindsFail() throws {
        let f = try SyncGolden.load(), history = try HistoryStore.inMemory(), store = SyncStore(history: history)
        try store.activate(f.profile, enabled: true)
        try history.pool.write { db in try db.execute(sql: "CREATE TRIGGER fail_outbox BEFORE INSERT ON sync_outbox BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END") }
        XCTAssertThrowsError(try history.insert(Self.text("must roll back")))
        XCTAssertEqual(try history.listRecent().count, 0)
        try history.pool.write { db in try db.execute(sql: "DROP TRIGGER fail_outbox") }
        let id = try history.insert(Self.text("tracked"))
        XCTAssertEqual(try store.counts(f.profile.profileID).pending, 1)
        try history.pool.write { db in try db.execute(sql: "UPDATE items SET kind='unknown-kind' WHERE id=?", arguments: [id]) }
        XCTAssertThrowsError(try history.itemByID(id))
    }

    func testDisabledNewCopiesStayLocalAndImageLimitIsWholeRecord() throws {
        let f = try SyncGolden.load(), history = try HistoryStore.inMemory(), store = SyncStore(history: history)
        try store.activate(f.profile, enabled: false)
        let id = try history.insert(Self.text("copied while paused"))
        try store.setEnabled(true, profileID: f.profile.profileID); try history.togglePin(id: id)
        XCTAssertEqual(try store.counts(f.profile.profileID).pending, 0)
        _ = try history.insertImage(bytes: Data(repeating: 42, count: SyncJSON.maxImageBytes + 1), mimeType: "image/png", sourceBundleID: nil, sourceAppName: nil, now: 1700000000)
        XCTAssertEqual(try store.counts(f.profile.profileID).pending, 0)
        XCTAssertEqual(try store.backfill(f.profile.profileID), 1)
    }

    func testFrozenOperationSurvivesReopenAndLateAckCannotReplaceNewDelete() throws {
        let f = try SyncGolden.load(), crypto = try f.profile.verify(masterKey: f.profile.derive(password: f.password))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("history.sqlite").path
        let history = try HistoryStore(path: path), store = SyncStore(history: history)
        try store.activate(f.profile, enabled: true)
        let id = try history.insert(Self.text("durable operation"))
        let pending = try XCTUnwrap(store.next(profile: f.profile, crypto: crypto))
        let reopened = SyncStore(history: try HistoryStore(path: path))
        XCTAssertEqual(try reopened.next(profile: f.profile, crypto: crypto)?.operation, pending.operation)
        try store.setEnabled(false, profileID: f.profile.profileID); try history.delete(id: id)
        try reopened.acknowledge(SyncAck(operationID: pending.id, revision: "1"), pending: pending, profileID: f.profile.profileID)
        XCTAssertNil(try history.itemByID(id)); XCTAssertEqual(try reopened.counts(f.profile.profileID).pending, 1)
        let next = try XCTUnwrap(reopened.next(profile: f.profile, crypto: crypto))
        XCTAssertEqual(next.intent, "delete")
    }

    func testV4KeepsLegacyRowsAndScopesNewCursorByProfile() throws {
        let db = try DatabaseQueue(); var m = DatabaseMigrator(); Migrations.register(&m)
        try m.migrate(db, upTo: "v3")
        try db.write { db in
            try db.execute(sql: "INSERT INTO sync_state VALUES ('cloud_pull_cursor','123456')")
            _ = try HistoryStore._insert(db, item: Self.text("legacy stays"))
        }
        try m.migrate(db)
        try db.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key='cloud_pull_cursor'"), "123456")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT content FROM items"), "legacy stays")
            XCTAssertTrue(try db.tableExists("sync_outbox")); XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM sync_profiles"), 0)
        }
    }

    nonisolated static func text(_ text: String) -> ClipItem {
        ClipItem(content: text, contentHash: ClipItem.contentHash(of: text), sourceBundleID: "test.synthetic",
                 sourceAppName: "Synthetic", createdAt: Int64(Date().timeIntervalSince1970), pinned: false, byteSize: text.utf8.count, truncated: false)
    }
}

@MainActor
final class SyncHTTPIntegrationTests: XCTestCase {
    struct Server {
        let process: Process; let transport: SyncTransport
        func stop() { process.terminate(); process.waitUntilExit() }
    }
    func server() throws -> Server {
        guard let path = ProcessInfo.processInfo.environment["CLIP_SYNC_TEST_SERVER"] else {
            throw XCTSkip("Set CLIP_SYNC_TEST_SERVER to the built service's scripts/test-server.mjs for actual HTTP interop.")
        }
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = ["node", path]
        process.standardOutput = out; process.standardError = FileHandle.nullDevice
        try process.run()
        guard let line = String(data: out.fileHandleForReading.availableData, encoding: .utf8), let port = Int(line.trimmed), (1...65535).contains(port) else {
            if process.isRunning { process.terminate() }; process.waitUntilExit(); throw SyncError.invalidData
        }
        return Server(process: process, transport: try SyncTransport(address: "http://127.0.0.1:\(port)", token: "synthetic-integration-test-token-12345", allowLoopbackHTTP: true))
    }
    func pair(_ transport: SyncTransport) async throws -> (SyncProfile, Data, HistoryStore, HistoryStore) {
        let p = try await SyncEngine.connect(transport: transport, password: "synthetic-long-password")
        let a = try HistoryStore.inMemory(), b = try HistoryStore.inMemory()
        try SyncStore(history: a).activate(p.profile, enabled: true); try SyncStore(history: b).activate(p.profile, enabled: true)
        return (p.profile, p.masterKey, a, b)
    }
    func cycle(_ history: HistoryStore, _ profile: SyncProfile, _ key: Data, _ transport: SyncTransport) async throws {
        let engine = try SyncEngine(profile: profile, masterKey: key, transport: transport, store: SyncStore(history: history))
        while try await engine.cycle() {}
    }

    func testTwoClientsFullImageDeletionExclusionAndExplicitRestore() async throws {
        let server = try server(); defer { server.stop() }
        let (p, key, a, b) = try await pair(server.transport)
        let f = try SyncGolden.load(), bytes = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(f.records[1].envelope.imageBase64)))
        let imageID = try a.insertImage(bytes: bytes, mimeType: "image/png", sourceBundleID: nil, sourceAppName: nil, now: Int64(Date().timeIntervalSince1970))
        let textID = try a.insert(SyncTests.text("synthetic shared text"))
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertEqual(try b.listRecent().count, 2); XCTAssertEqual(try SyncStore(history: b).counts(p.profileID).pending, 0)
        let imageB = try XCTUnwrap(b.itemByContentHash(ClipItem.contentHash(of: bytes)))
        XCTAssertEqual(try b.blob(id: XCTUnwrap(imageB.blobID)), bytes)
        try a.setSyncExcluded(id: imageID, excluded: true); try a.togglePin(id: imageID)
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertNotNil(try a.itemByID(imageID)); XCTAssertNil(try b.itemByContentHash(imageB.contentHash))
        XCTAssertEqual(try SyncStore(history: a).counts(p.profileID).pending, 0)
        try a.setSyncExcluded(id: imageID, excluded: false)
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertEqual(try b.itemByContentHash(imageB.contentHash)?.pinned, true)
        try a.delete(id: textID); try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertNil(try b.itemByContentHash(ClipItem.contentHash(of: "synthetic shared text")))
    }

    func testLostResponsePauseAndDeletionBeforeRetryNeverResurrect() async throws {
        let server = try server(); defer { server.stop() }
        let (p, key, a, b) = try await pair(server.transport), state = SyncStore(history: a), crypto = try p.verify(masterKey: key)
        let id = try a.insert(SyncTests.text("lost response"))
        let request = try XCTUnwrap(state.next(profile: p, crypto: crypto))
        _ = try await server.transport.operate(request.operation) // Commit without delivering the ack to local storage.
        try state.setEnabled(false, profileID: p.profileID); try a.delete(id: id)
        _ = try a.insert(SyncTests.text("private while paused"))
        do { try await cycle(a, p, key, server.transport); XCTFail("disabled sync should not start a request") } catch is CancellationError {}
        try state.setEnabled(true, profileID: p.profileID)
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertEqual(try b.listRecent().count, 0); XCTAssertEqual(try a.listRecent().count, 1)
        XCTAssertEqual(try state.counts(p.profileID).pending, 0)
        let page = try await server.transport.changes(profileID: p.profileID, cursor: "0")
        XCTAssertEqual(page.nextCursor, "2"); XCTAssertEqual(page.records.first?.deleted, true)
    }

    func testConcurrentPinVersusDeletionKeepsLocalConflictUntilExplicitRestore() async throws {
        let server = try server(); defer { server.stop() }
        let (p, key, a, b) = try await pair(server.transport), stateB = SyncStore(history: b)
        let id = try a.insert(SyncTests.text("conflicting content"))
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        let bID = try XCTUnwrap(b.listRecent().first?.id); try b.togglePin(id: bID)
        _ = try stateB.next(profile: p, crypto: p.verify(masterKey: key))
        try a.delete(id: id); try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        XCTAssertEqual(try stateB.counts(p.profileID).blocked, 1); XCTAssertEqual(try b.itemByID(bID)?.pinned, true)
        XCTAssertNil(try a.itemByContentHash(ClipItem.contentHash(of: "conflicting content")))
        try b.setSyncExcluded(id: bID, excluded: false)
        try await cycle(b, p, key, server.transport); try await cycle(a, p, key, server.transport)
        XCTAssertEqual(try a.listRecent().first?.pinned, true); XCTAssertEqual(try stateB.counts(p.profileID).blocked, 0)
    }

    func testWrongPasswordDoesNotChangeLocalState() async throws {
        let server = try server(); defer { server.stop() }
        let (p, _, a, _) = try await pair(server.transport)
        do { _ = try await SyncEngine.connect(transport: server.transport, password: "incorrect-long-password"); XCTFail("wrong password accepted") }
        catch SyncError.wrongPassword {}
        XCTAssertEqual(try SyncStore(history: a).activeProfile(), p)
        XCTAssertEqual(try SyncStore(history: a).cursor(p.profileID), "0")
        let remote = try await server.transport.profile()
        XCTAssertEqual(remote, p)
    }

    func testFixedWorkloadPreservesThousandTextsAndTwentyCompleteImages() async throws {
        let server = try server(); defer { server.stop() }
        let (p, key, a, b) = try await pair(server.transport)
        let f = try SyncGolden.load()
        let png = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(f.records[1].envelope.imageBase64)))
        for index in 0..<1000 { _ = try a.insert(SyncTests.text("workload synthetic text \(index)")) }
        var hashes = Set<String>()
        for index in 0..<20 {
            var bytes = png
            bytes.append(Data(repeating: UInt8(index), count: 1024 * 1024 - bytes.count))
            hashes.insert(ClipItem.contentHash(of: bytes))
            _ = try a.insertImage(bytes: bytes, mimeType: "image/png", sourceBundleID: nil, sourceAppName: nil,
                                  now: Int64(Date().timeIntervalSince1970))
        }
        let health = Task {
            var slowest: TimeInterval = 0
            for _ in 0..<20 {
                let start = Date()
                let (_, response) = try await URLSession.shared.data(from: server.transport.baseURL.appendingPathComponent("healthz"))
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                slowest = max(slowest, Date().timeIntervalSince(start))
                try await Task.sleep(for: .milliseconds(100))
            }
            return slowest
        }
        let start = Date()
        try await cycle(a, p, key, server.transport); try await cycle(b, p, key, server.transport)
        let slowest = try await health.value
        XCTAssertLessThan(slowest, 2)
        let textCount = try await b.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM items WHERE kind='text'") }
        XCTAssertEqual(textCount, 1000)
        for hash in hashes {
            let item = try XCTUnwrap(b.itemByContentHash(hash))
            let bytes = try XCTUnwrap(b.blob(id: XCTUnwrap(item.blobID)))
            XCTAssertEqual(bytes.count, 1024 * 1024); XCTAssertEqual(ClipItem.contentHash(of: bytes), hash)
        }
        XCTAssertEqual(try SyncStore(history: b).counts(p.profileID).pending, 0)
        print("CLIP_WORKLOAD:text=1000:image=20:image_bytes=1048576:seconds=\(Date().timeIntervalSince(start)):health_max_seconds=\(slowest)")
    }
}
