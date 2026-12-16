import Foundation
import GRDB

/// Captured in the same transaction as a user mutation. No network or Keychain access occurs here.
struct SyncLocalContent: Codable, Sendable {
    var kind: String; var pinned: Bool; var createdAt: Int64; var contentHash: String
    var content: String?; var imageBase64: String?; var mimeType: String?
    var sourceBundleID: String?; var sourceAppName: String?; var truncated: Bool

    init(db: Database, item: ClipItem) throws {
        kind = item.kind.rawValue; pinned = item.pinned; createdAt = item.createdAt; contentHash = item.contentHash
        sourceBundleID = item.sourceBundleID; sourceAppName = item.sourceAppName; truncated = item.truncated
        if item.kind == .text {
            guard item.content.utf8.count <= SyncJSON.maxTextBytes else { throw SyncError.oversized }
            content = item.content
        } else {
            guard let id = item.blobID, let bytes = try Data.fetchOne(db, sql: "SELECT bytes FROM clip_blobs WHERE id=?", arguments: [id]), !bytes.isEmpty else { throw SyncError.missingContent }
            guard bytes.count <= SyncJSON.maxImageBytes else { throw SyncError.oversized }
            guard ClipItem.contentHash(of: bytes) == item.contentHash else { throw SyncError.invalidData }
            imageBase64 = bytes.base64EncodedString(); mimeType = item.mimeType
        }
    }
    init(_ envelope: SyncEnvelope) {
        kind = envelope.kind; pinned = envelope.pinned; createdAt = envelope.createdAt; contentHash = envelope.contentHash
        content = envelope.content; imageBase64 = envelope.imageBase64; mimeType = envelope.mimeType
        sourceBundleID = envelope.sourceBundleID; sourceAppName = envelope.sourceAppName; truncated = envelope.truncated
    }
    func envelope(profile: SyncProfile, crypto: CryptoBox) -> SyncEnvelope {
        SyncEnvelope(profileID: profile.profileID, itemKey: crypto.name(forContentHash: contentHash), kind: kind,
                    pinned: pinned, createdAt: createdAt, contentHash: contentHash, content: content,
                    imageBase64: imageBase64, mimeType: mimeType, sourceBundleID: sourceBundleID, sourceAppName: sourceAppName, truncated: truncated)
    }
}

struct SyncPending: Sendable {
    let sequence: Int64; let id: String; let hash: String; let intent: String
    let payload: Data?; let operation: Data
}

struct SyncStore: Sendable {
    let history: HistoryStore
    enum Change { case capture, pin, delete, exclude }

    static func recordChange(_ db: Database, item: ClipItem, reason: Change) throws {
        guard let profile = try Row.fetchOne(db, sql: "SELECT profile_id,enabled FROM sync_profiles WHERE active=1") else { return }
        let id: String = profile["profile_id"], enabled: Bool = profile["enabled"]
        let entry = try Row.fetchOne(db, sql: "SELECT * FROM sync_entries WHERE profile_id=? AND content_hash=?", arguments: [id, item.contentHash])
        let pending = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sync_outbox WHERE profile_id=? AND content_hash=?)", arguments: [id, item.contentHash]) == true
        let tracked = entry != nil || pending
        let intent: String
        switch reason {
        case .capture:
            guard enabled, !item.syncExcluded, (entry?["deleted"] as Bool?) != true else { return }
            if pending { return }
            if let entry {
                if let pinned: Bool = entry["pinned"] {
                    try db.execute(sql: "UPDATE items SET pinned=? WHERE content_hash=? AND sync_excluded=0", arguments: [pinned, item.contentHash])
                }
                return
            }
            intent = "put"
        case .pin:
            guard tracked, !item.syncExcluded, (entry?["deleted"] as Bool?) != true else { return }
            intent = "pin"
        case .delete:
            guard tracked else { return }
            intent = "delete"
        case .exclude:
            intent = item.syncExcluded ? "delete" : "restore"
        }
        let payload: Data?
        if intent == "delete" { payload = nil }
        else {
            do { payload = try SyncJSON.encode(SyncLocalContent(db: db, item: item)) }
            catch SyncError.oversized { return }
            catch SyncError.missingContent { return }
        }
        try enqueue(db, profileID: id, hash: item.contentHash, intent: intent, payload: payload)
    }

    private static func enqueue(_ db: Database, profileID: String, hash: String, intent: String, payload: Data?) throws {
        // A sealed request may have committed even if its response was lost. Never rewrite it for a retry.
        try db.execute(sql: "DELETE FROM sync_outbox WHERE profile_id=? AND content_hash=? AND (operation IS NULL OR blocked IS NOT NULL)", arguments: [profileID, hash])
        try db.execute(sql: "INSERT INTO sync_outbox(operation_id,profile_id,content_hash,intent,payload) VALUES (?,?,?,?,?)",
                       arguments: [UUID().uuidString.lowercased(), profileID, hash, intent, payload])
    }

    func activate(_ profile: SyncProfile, enabled: Bool) throws {
        try profile.validate()
        let data = try SyncJSON.encode(profile)
        try history.pool.write { db in
            if let existing = try Data.fetchOne(db, sql: "SELECT profile_json FROM sync_profiles WHERE profile_id=?", arguments: [profile.profileID]), existing != data { throw SyncError.invalidData }
            try db.execute(sql: "UPDATE sync_profiles SET active=0,enabled=0")
            try db.execute(sql: "INSERT INTO sync_profiles(profile_id,profile_json,active,enabled) VALUES (?,?,1,?) ON CONFLICT(profile_id) DO UPDATE SET active=1,enabled=excluded.enabled",
                           arguments: [profile.profileID, data, enabled])
        }
    }
    func activeProfile() throws -> SyncProfile? {
        try history.pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT profile_json FROM sync_profiles WHERE active=1") else { return nil }
            return try SyncJSON.decode(data, keys: SyncProfile.fields)
        }
    }
    func setEnabled(_ enabled: Bool, profileID: String) throws {
        try history.pool.write { db in
            try db.execute(sql: "UPDATE sync_profiles SET enabled=? WHERE active=1 AND profile_id=?", arguments: [enabled, profileID])
        }
    }
    func isEnabled(_ profileID: String) throws -> Bool {
        try history.pool.read { db in try Bool.fetchOne(db, sql: "SELECT enabled FROM sync_profiles WHERE active=1 AND profile_id=?", arguments: [profileID]) == true }
    }
    func cursor(_ profileID: String) throws -> String {
        try history.pool.read { db in
            guard let cursor = try String.fetchOne(db, sql: "SELECT cursor FROM sync_profiles WHERE profile_id=?", arguments: [profileID]) else { throw SyncError.notConnected }
            _ = try SyncJSON.revision(cursor); return cursor
        }
    }
    func counts(_ profileID: String) throws -> (pending: Int, blocked: Int) {
        try history.pool.read { db in
            let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE profile_id=?", arguments: [profileID]) ?? 0
            let blocked = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE profile_id=? AND blocked IS NOT NULL", arguments: [profileID]) ?? 0
            return (pending, blocked)
        }
    }
    enum ItemStatus { case synced, pending, conflict }
    func itemStatuses() throws -> [String: ItemStatus] {
        try history.pool.read { db in
            var result: [String: ItemStatus] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT content_hash,deleted FROM sync_entries WHERE profile_id IN (SELECT profile_id FROM sync_profiles WHERE active=1) AND content_hash IS NOT NULL") {
                result[row["content_hash"]] = (row["deleted"] as Bool) ? .conflict : .synced
            }
            for row in try Row.fetchAll(db, sql: "SELECT content_hash,MAX(blocked IS NOT NULL) AS blocked FROM sync_outbox WHERE profile_id IN (SELECT profile_id FROM sync_profiles WHERE active=1) GROUP BY content_hash") {
                result[row["content_hash"]] = (row["blocked"] as Bool) ? .conflict : .pending
            }
            return result
        }
    }
    @discardableResult
    func backfill(_ profileID: String) throws -> Int {
        try history.pool.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT enabled FROM sync_profiles WHERE profile_id=? AND active=1", arguments: [profileID]) == true else { throw SyncError.notConnected }
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM items WHERE sync_excluded=0 ORDER BY id")
            var count = 0
            for row in rows {
                let item = try HistoryStore.itemFromRow(row)
                // A backfill never overwrites an existing explicit intention or resurrects a deletion.
                let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sync_entries WHERE profile_id=? AND content_hash=? UNION ALL SELECT 1 FROM sync_outbox WHERE profile_id=? AND content_hash=?)",
                                               arguments: [profileID, item.contentHash, profileID, item.contentHash]) == true
                if exists { continue }
                let before = db.totalChangesCount
                try Self.recordChange(db, item: item, reason: .capture)
                if db.totalChangesCount > before { count += 1 }
            }
            return count
        }
    }

    func next(profile: SyncProfile, crypto: CryptoBox) throws -> SyncPending? {
        try history.pool.write { db in
            while let row = try Row.fetchOne(db, sql: "SELECT * FROM sync_outbox WHERE profile_id=? AND blocked IS NULL ORDER BY (intent='delete') DESC,sequence LIMIT 1", arguments: [profile.profileID]) {
                let sequence: Int64 = row["sequence"], id: String = row["operation_id"], hash: String = row["content_hash"], intent: String = row["intent"]
                let payload: Data? = row["payload"]
                if let operation: Data = row["operation"] { return SyncPending(sequence: sequence, id: id, hash: hash, intent: intent, payload: payload, operation: operation) }
                guard ["put", "pin", "delete", "restore"].contains(intent), SyncJSON.hash(hash) else { throw SyncError.invalidData }
                let key = crypto.name(forContentHash: hash)
                let entry = try Row.fetchOne(db, sql: "SELECT * FROM sync_entries WHERE profile_id=? AND item_key=?", arguments: [profile.profileID, key])
                let deleted = (entry?["deleted"] as Bool?) == true
                if deleted && intent != "restore" && intent != "delete" {
                    try db.execute(sql: "UPDATE sync_outbox SET blocked='REMOTE_DELETED' WHERE sequence=?", arguments: [sequence]); continue
                }
                let revision = (entry?["revision"] as Int64?) ?? 0
                var input: SyncRecordInput?
                if intent != "delete" {
                    guard let payload else { throw SyncError.invalidData }
                    let content = try JSONDecoder().decode(SyncLocalContent.self, from: payload)
                    guard content.contentHash == hash else { throw SyncError.invalidData }
                    input = try SyncRecordInput(envelope: content.envelope(profile: profile, crypto: crypto), crypto: crypto)
                }
                let op = SyncOperation(operationID: id, profileID: profile.profileID, itemKey: key,
                                      action: intent == "delete" ? "delete" : deleted ? "restore" : "put", baseRevision: String(revision), record: input)
                let data = try SyncJSON.encode(op)
                try db.execute(sql: "UPDATE sync_outbox SET operation=? WHERE sequence=?", arguments: [data, sequence])
                return SyncPending(sequence: sequence, id: id, hash: hash, intent: intent, payload: payload, operation: data)
            }
            return nil
        }
    }

    func acknowledge(_ ack: SyncAck, pending: SyncPending, profileID: String) throws {
        let revision = try SyncJSON.revision(ack.revision, allowZero: false)
        let op = try JSONDecoder().decode(SyncOperation.self, from: pending.operation)
        guard ack.operationID == pending.id, op.profileID == profileID else { throw SyncError.invalidData }
        try history.pool.write { db in
            guard let current = try Row.fetchOne(db, sql: "SELECT operation FROM sync_outbox WHERE sequence=? AND operation_id=? AND profile_id=?", arguments: [pending.sequence, pending.id, profileID]), current["operation"] as Data? == pending.operation else { return }
            try Self.remember(db, profileID: profileID, key: op.itemKey, hash: pending.hash, revision: revision, deleted: op.action == "delete", pinned: op.record?.pinned)
            // Late acks only retire their exact request; they never replace an item's current contents.
            try db.execute(sql: "DELETE FROM sync_outbox WHERE sequence=?", arguments: [pending.sequence])
            if op.action == "delete" {
                try db.execute(sql: "DELETE FROM sync_outbox WHERE profile_id=? AND content_hash=? AND sequence<?", arguments: [profileID, pending.hash, pending.sequence])
            }
        }
    }

    private static func remember(_ db: Database, profileID: String, key: String, hash: String?, revision: Int64, deleted: Bool, pinned: Bool?) throws {
        try db.execute(sql: """
            INSERT INTO sync_entries(profile_id,item_key,content_hash,revision,deleted,pinned) VALUES (?,?,?,?,?,?)
            ON CONFLICT(profile_id,item_key) DO UPDATE SET content_hash=COALESCE(excluded.content_hash,sync_entries.content_hash),
              revision=MAX(excluded.revision,sync_entries.revision),
              pinned=CASE WHEN excluded.revision >= sync_entries.revision THEN excluded.pinned ELSE sync_entries.pinned END,
              deleted=CASE WHEN excluded.revision >= sync_entries.revision THEN excluded.deleted ELSE sync_entries.deleted END
            """, arguments: [profileID, key, hash, revision, deleted, pinned])
    }

    func apply(_ page: SyncPage, from cursor: String, profile: SyncProfile, crypto: CryptoBox) throws {
        let envelopes = try page.validate(profile: profile, cursor: cursor, crypto: crypto)
        try history.pool.write { db in
            guard try String.fetchOne(db, sql: "SELECT cursor FROM sync_profiles WHERE profile_id=?", arguments: [profile.profileID]) == cursor else { throw SyncError.invalidData }
            for (record, envelope) in zip(page.records, envelopes) { try Self.importRecord(db, record: record, envelope: envelope) }
            try db.execute(sql: "UPDATE sync_profiles SET cursor=? WHERE profile_id=?", arguments: [page.nextCursor, profile.profileID])
        }
    }

    private static func importRecord(_ db: Database, record: SyncRecord, envelope: SyncEnvelope?) throws {
        let previous = try Row.fetchOne(db, sql: "SELECT * FROM sync_entries WHERE profile_id=? AND item_key=?", arguments: [record.profileID, record.itemKey])
        let revision = try SyncJSON.revision(record.revision, allowZero: false)
        if let old: Int64 = previous?["revision"], old >= revision { return }
        let hash = envelope?.contentHash ?? previous?["content_hash"] as String?
        try remember(db, profileID: record.profileID, key: record.itemKey, hash: hash, revision: revision, deleted: record.deleted, pinned: record.pinned)
        guard let hash else { return } // Unknown tombstone stays addressable by HMAC until content appears locally.
        let pending = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sync_outbox WHERE profile_id=? AND content_hash=?)", arguments: [record.profileID, hash]) == true
        if record.deleted {
            if pending {
                try db.execute(sql: "UPDATE sync_outbox SET blocked='REMOTE_DELETED' WHERE profile_id=? AND content_hash=? AND intent NOT IN ('delete','restore')", arguments: [record.profileID, hash])
            } else { try db.execute(sql: "DELETE FROM items WHERE content_hash=? AND sync_excluded=0", arguments: [hash]) }
            return
        }
        guard !pending, let envelope else { return }
        try install(db, envelope: envelope)
    }

    private static func install(_ db: Database, envelope: SyncEnvelope) throws {
        let existing = try Row.fetchOne(db, sql: "SELECT * FROM items WHERE content_hash=? LIMIT 1", arguments: [envelope.contentHash]).map(HistoryStore.itemFromRow)
        if existing?.syncExcluded == true { return }
        var blobID: Int64?
        if let image = envelope.imageBase64 {
            let bytes = try SyncJSON.base64(image, min: 1, max: SyncJSON.maxImageBytes)
            try db.execute(sql: "INSERT INTO clip_blobs(sha256,bytes,byte_size,created_at) VALUES (?,?,?,?) ON CONFLICT(sha256) DO NOTHING", arguments: [envelope.contentHash, bytes, bytes.count, envelope.createdAt])
            blobID = try Int64.fetchOne(db, sql: "SELECT id FROM clip_blobs WHERE sha256=?", arguments: [envelope.contentHash])
        }
        guard let kind = ClipKind(rawValue: envelope.kind) else { throw SyncError.invalidData }
        let byteSize = kind == .text ? (envelope.content?.utf8.count ?? 0) : (try SyncJSON.base64(envelope.imageBase64 ?? "", min: 1, max: SyncJSON.maxImageBytes).count)
        if let id = existing?.id {
            // Keep this device's copy ordering and source attribution; a pull is not a new local copy.
            try db.execute(sql: "UPDATE items SET content=?,pinned=?,byte_size=?,truncated=?,kind=?,blob_id=?,mime_type=? WHERE id=?",
                           arguments: [envelope.content ?? "", envelope.pinned, byteSize, envelope.truncated, envelope.kind, blobID, envelope.mimeType, id])
        } else {
            _ = try HistoryStore._insert(db, item: ClipItem(content: envelope.content ?? "", contentHash: envelope.contentHash,
                sourceBundleID: envelope.sourceBundleID, sourceAppName: envelope.sourceAppName, createdAt: envelope.createdAt,
                pinned: envelope.pinned, byteSize: byteSize, truncated: envelope.truncated, kind: kind, blobID: blobID, mimeType: envelope.mimeType))
        }
    }

    func resolve(_ failure: SyncRemoteFailure, pending: SyncPending, profile: SyncProfile, crypto: CryptoBox) throws {
        guard failure.code == "VERSION_CONFLICT", let current = failure.current else { throw failure }
        let envelope = try current.open(profile: profile, crypto: crypto)
        guard current.itemKey == crypto.name(forContentHash: pending.hash) else { throw SyncError.invalidData }
        try history.pool.write { db in
            try Self.remember(db, profileID: profile.profileID, key: current.itemKey, hash: pending.hash,
                              revision: SyncJSON.revision(current.revision, allowZero: false), deleted: current.deleted, pinned: current.pinned)
            if current.deleted && pending.intent != "restore" {
                try db.execute(sql: "UPDATE sync_outbox SET blocked='REMOTE_DELETED' WHERE sequence=?", arguments: [pending.sequence])
                return
            }
            try db.execute(sql: "DELETE FROM sync_outbox WHERE sequence=? AND operation_id=?", arguments: [pending.sequence, pending.id])
            let newer = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sync_outbox WHERE profile_id=? AND content_hash=? AND sequence>?)", arguments: [profile.profileID, pending.hash, pending.sequence]) == true
            if newer { return }
            if current.deleted { // Explicit restore is rebased after observing the current tombstone.
                try Self.enqueue(db, profileID: profile.profileID, hash: pending.hash, intent: "restore", payload: pending.payload)
            } else if pending.intent == "pin", let envelope, let payload = pending.payload {
                let desired = try JSONDecoder().decode(SyncLocalContent.self, from: payload)
                var rebased = SyncLocalContent(envelope); rebased.pinned = desired.pinned
                try Self.enqueue(db, profileID: profile.profileID, hash: pending.hash, intent: "pin", payload: SyncJSON.encode(rebased))
            } else if let envelope {
                // Concurrent initial copies deduplicate; keep the accepted record rather than replaying a stale snapshot.
                try Self.install(db, envelope: envelope)
            }
        }
    }
}
