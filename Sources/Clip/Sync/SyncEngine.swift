import Foundation

actor SyncEngine {
    let profile: SyncProfile
    private let crypto: CryptoBox
    private let transport: SyncTransport
    private let store: SyncStore
    private var running = false

    init(profile: SyncProfile, masterKey: Data, transport: SyncTransport, store: SyncStore) throws {
        self.profile = profile; self.crypto = try profile.verify(masterKey: masterKey)
        self.transport = transport; self.store = store
    }

    /// Used before any local credential/configuration write. The loser of concurrent creation joins the winner.
    static func connect(transport: SyncTransport, password: String, preferredSalt: Data? = nil,
                        expectedMasterKey: Data? = nil) async throws -> (profile: SyncProfile, masterKey: Data) {
        var remote = try await transport.profile()
        if remote == nil {
            let candidate = try preferredSalt.map { try SyncProfile.make(password: password, salt: $0) } ?? SyncProfile.make(password: password)
            if let expectedMasterKey, candidate.1 != expectedMasterKey { throw SyncError.wrongPassword }
            do { remote = try await transport.createProfile(candidate.0) }
            catch let error as SyncRemoteFailure where error.code == "PROFILE_EXISTS" { remote = try await transport.profile() }
        }
        guard let profile = remote else { throw SyncError.invalidData }
        let key = try profile.derive(password: password)
        _ = try profile.verify(masterKey: key)
        return (profile, key)
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        guard try store.isEnabled(profile.profileID) else { throw CancellationError() }
    }

    /// Serial across suspension points. The owner cancels this task when disabled; exact late acks are harmless.
    func cycle() async throws -> Bool {
        guard !running else { return false }
        running = true; defer { running = false }
        try checkActive()
        guard let remote = try await transport.profile(), remote == profile else { throw SyncError.invalidData }
        var sent = 0
        while sent < 50 {
            try checkActive()
            guard let pending = try store.next(profile: profile, crypto: crypto) else { break }
            try checkActive()
            do {
                let ack = try await transport.operate(pending.operation)
                try store.acknowledge(ack, pending: pending, profileID: profile.profileID)
            } catch let error as SyncRemoteFailure where error.code == "VERSION_CONFLICT" {
                try store.resolve(error, pending: pending, profile: profile, crypto: crypto)
            }
            sent += 1
        }
        var more = true; var pages = 0
        while more && pages < 20 {
            try checkActive()
            let cursor = try store.cursor(profile.profileID)
            let page = try await transport.changes(profileID: profile.profileID, cursor: cursor)
            try checkActive()
            try store.apply(page, from: cursor, profile: profile, crypto: crypto)
            more = page.hasMore; pages += 1
        }
        return more || sent == 50
    }
}
