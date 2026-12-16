import Foundation
import CryptoKit

extension String {
    /// Trims leading and trailing whitespace and newlines (common when pasting credentials).
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum SyncError: Error, Equatable, LocalizedError {
    case invalidData, wrongPassword, oversized, missingContent, notConnected, conflict

    var errorDescription: String? {
        switch self {
        case .invalidData: "同步数据或协议不兼容，进度已保留。"
        case .wrongPassword: "同步密码不正确，原有密钥和同步进度未改变。"
        case .oversized: "内容超过同步大小限制，已保留在本机。"
        case .missingContent: "本地内容不完整，请先恢复或迁移原始图片。"
        case .notConnected: "请先连接同步服务器。"
        case .conflict: "该条目已在其他设备删除，本机副本已保留；可明确选择恢复同步。"
        }
    }
}

enum SyncJSON {
    static let maxImageBytes = 2 * 1024 * 1024
    static let maxTextBytes = 256 * 1024
    static let maxCipherBytes = 3 * 1024 * 1024
    static let maxPageBytes = 8 * 1024 * 1024

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    static func object(_ value: Any, keys: Set<String>) throws -> [String: Any] {
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: keys) else { throw SyncError.invalidData }
        return object
    }
    static func decode<T: Decodable>(_ data: Data, keys: Set<String>, as type: T.Type = T.self) throws -> T {
        _ = try object(JSONSerialization.jsonObject(with: data), keys: keys)
        do { return try JSONDecoder().decode(type, from: data) } catch { throw SyncError.invalidData }
    }
    static func revision(_ value: String, allowZero: Bool = true) throws -> Int64 {
        guard value.range(of: "^(0|[1-9][0-9]{0,15})$", options: .regularExpression) != nil,
              let number = Int64(value), number <= 9_007_199_254_740_991, allowZero || number > 0 else { throw SyncError.invalidData }
        return number
    }
    static func uuid(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    static func hash(_ value: String) -> Bool { value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil }
    static func base64(_ value: String, min: Int, max: Int) throws -> Data {
        guard value.utf8.count <= ((max + 2) / 3) * 4, let bytes = Data(base64Encoded: value),
              (min...max).contains(bytes.count), bytes.base64EncodedString() == value else { throw SyncError.invalidData }
        return bytes
    }
}

struct SyncProfile: Codable, Sendable, Equatable {
    var protocolVersion: Int = 1
    var profileID: String
    var kdfSalt: String
    var kdfIterations: Int = 200_000
    var keyCheck: String
    static let fields: Set<String> = ["protocolVersion", "profileID", "kdfSalt", "kdfIterations", "keyCheck"]

    func validate() throws {
        guard protocolVersion == 1, SyncJSON.uuid(profileID), kdfIterations == 200_000 else { throw SyncError.invalidData }
        _ = try SyncJSON.base64(kdfSalt, min: 16, max: 16)
        _ = try SyncJSON.base64(keyCheck, min: 28, max: 4096)
    }
    struct KeyCheck: Codable { let protocolVersion: Int; let profileID: String; let purpose: String }
    func verify(masterKey: Data) throws -> CryptoBox {
        try validate()
        guard masterKey.count == 32 else { throw SyncError.wrongPassword }
        let crypto = CryptoBox(masterKey: masterKey)
        let data: Data
        do { data = try crypto.open(try SyncJSON.base64(keyCheck, min: 28, max: 4096)) }
        catch { throw SyncError.wrongPassword }
        let check: KeyCheck = try SyncJSON.decode(data, keys: ["protocolVersion", "profileID", "purpose"])
        guard check.protocolVersion == 1, check.profileID == profileID, check.purpose == "clip.sync.profile" else { throw SyncError.wrongPassword }
        return crypto
    }
    func derive(password: String) throws -> Data {
        try validate()
        return KeyDerivation.pbkdf2_sha256(password: password, salt: try SyncJSON.base64(kdfSalt, min: 16, max: 16), iterations: 200_000, keyLength: 32)
    }
    static func make(password: String, salt: Data = Data((0..<16).map { _ in UInt8.random(in: 0...255) })) throws -> (Self, Data) {
        guard password.count >= 12, salt.count == 16 else { throw SyncError.invalidData }
        let key = KeyDerivation.pbkdf2_sha256(password: password, salt: salt, iterations: 200_000, keyLength: 32)
        return (try make(masterKey: key, salt: salt), key)
    }
    static func make(masterKey: Data, salt: Data) throws -> Self {
        guard masterKey.count == 32, salt.count == 16 else { throw SyncError.invalidData }
        let id = UUID().uuidString.lowercased()
        let check = KeyCheck(protocolVersion: 1, profileID: id, purpose: "clip.sync.profile")
        return Self(profileID: id, kdfSalt: salt.base64EncodedString(), keyCheck: try CryptoBox(masterKey: masterKey).seal(SyncJSON.encode(check)).base64EncodedString())
    }
}

struct SyncEnvelope: Codable, Sendable, Equatable {
    var protocolVersion: Int = 1
    var profileID: String
    var itemKey: String
    var kind: String
    var pinned: Bool
    var createdAt: Int64
    var contentHash: String
    var content: String?
    var imageBase64: String?
    var mimeType: String?
    var sourceBundleID: String?
    var sourceAppName: String?
    var truncated: Bool
    static let fields: Set<String> = ["protocolVersion", "profileID", "itemKey", "kind", "pinned", "createdAt", "contentHash", "content", "imageBase64", "mimeType", "sourceBundleID", "sourceAppName", "truncated"]

    func validate(crypto: CryptoBox) throws {
        guard protocolVersion == 1, SyncJSON.uuid(profileID), SyncJSON.hash(contentHash), SyncJSON.hash(itemKey),
              itemKey == crypto.name(forContentHash: contentHash), createdAt >= 0, createdAt <= 9_007_199_254_740_991,
              (sourceBundleID?.utf8.count ?? 0) <= 1024, (sourceAppName?.utf8.count ?? 0) <= 1024 else { throw SyncError.invalidData }
        if kind == "text" {
            guard let content, imageBase64 == nil, mimeType == nil, content.utf8.count <= SyncJSON.maxTextBytes,
                  ClipItem.contentHash(of: content) == contentHash else { throw SyncError.invalidData }
        } else if kind == "image" {
            guard content == nil, let imageBase64, let mimeType else { throw SyncError.invalidData }
            let bytes = try SyncJSON.base64(imageBase64, min: 1, max: SyncJSON.maxImageBytes)
            guard ClipItem.contentHash(of: bytes) == contentHash, ClipContent.isImage(bytes, mime: mimeType) else { throw SyncError.invalidData }
        } else { throw SyncError.invalidData }
    }
}

struct SyncRecordInput: Codable, Sendable, Equatable {
    var kind: String; var pinned: Bool; var createdAt: Int64; var ciphertext: String
    init(envelope: SyncEnvelope, crypto: CryptoBox) throws {
        try envelope.validate(crypto: crypto)
        kind = envelope.kind; pinned = envelope.pinned; createdAt = envelope.createdAt
        let bytes = try crypto.seal(SyncJSON.encode(envelope))
        guard bytes.count <= SyncJSON.maxCipherBytes else { throw SyncError.oversized }
        ciphertext = bytes.base64EncodedString()
    }
}
struct SyncOperation: Codable, Sendable, Equatable {
    var operationID: String; var profileID: String; var itemKey: String
    var action: String; var baseRevision: String; var record: SyncRecordInput?
}
struct SyncAck: Codable, Sendable { var operationID: String; var revision: String }
struct SyncRecord: Codable, Sendable {
    var profileID: String; var itemKey: String; var revision: String; var deleted: Bool
    var kind: String?; var pinned: Bool; var createdAt: Int64; var updatedAt: Int64; var ciphertext: String?
    static let fields: Set<String> = ["profileID", "itemKey", "revision", "deleted", "kind", "pinned", "createdAt", "updatedAt", "ciphertext"]

    func open(profile: SyncProfile, crypto: CryptoBox) throws -> SyncEnvelope? {
        guard profileID == profile.profileID, SyncJSON.hash(itemKey), createdAt >= 0, updatedAt >= 0,
              createdAt <= 9_007_199_254_740_991, updatedAt <= 9_007_199_254_740_991 else { throw SyncError.invalidData }
        _ = try SyncJSON.revision(revision, allowZero: false)
        if deleted {
            guard kind == nil, ciphertext == nil, !pinned else { throw SyncError.invalidData }
            return nil
        }
        guard let ciphertext else { throw SyncError.invalidData }
        let decoded = try crypto.open(SyncJSON.base64(ciphertext, min: 28, max: SyncJSON.maxCipherBytes))
        let envelope: SyncEnvelope = try SyncJSON.decode(decoded, keys: SyncEnvelope.fields)
        try envelope.validate(crypto: crypto)
        guard envelope.profileID == profileID, envelope.itemKey == itemKey, envelope.kind == kind,
              envelope.pinned == pinned, envelope.createdAt == createdAt else { throw SyncError.invalidData }
        return envelope
    }
}
struct SyncPage: Codable, Sendable {
    var profileID: String; var records: [SyncRecord]; var nextCursor: String; var hasMore: Bool
    func validate(profile: SyncProfile, cursor: String, crypto: CryptoBox) throws -> [SyncEnvelope?] {
        guard profileID == profile.profileID, records.count <= 50, !hasMore || !records.isEmpty else { throw SyncError.invalidData }
        var previous = try SyncJSON.revision(cursor); var seen = Set<String>()
        let decoded = try records.map { record in
            let rev = try SyncJSON.revision(record.revision, allowZero: false)
            guard rev > previous, seen.insert(record.itemKey).inserted else { throw SyncError.invalidData }
            previous = rev
            return try record.open(profile: profile, crypto: crypto)
        }
        guard try SyncJSON.revision(nextCursor) == previous else { throw SyncError.invalidData }
        return decoded
    }
}
