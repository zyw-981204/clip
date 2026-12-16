import Foundation
import Combine
import Network
import GRDB

struct SyncConnection: Codable {
    let address: String; let token: String; let masterKey: Data
}

/// One owner for connection, pause, polling and wakeups. Views only express user intent.
@MainActor
final class SyncSession: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var enabled = false
    @Published private(set) var address = ""
    @Published private(set) var message = "尚未连接"
    @Published private(set) var pending = 0
    @Published private(set) var conflicts = 0
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var connectionRevision = 0

    private let store: SyncStore
    private let keychain: KeychainStore
    private let defaults: UserDefaults
    private var profile: SyncProfile?
    private var engine: SyncEngine?
    private var worker: Task<Void, Never>?
    private var retiring: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?
    private let network = NWPathMonitor()
    private var generation = 0
    var onUpdate: (() -> Void)?

    init(history: HistoryStore, keychain: KeychainStore = KeychainStore(service: "dev.evan.clip.sync-v1"), defaults: UserDefaults = .standard) {
        store = SyncStore(history: history); self.keychain = keychain; self.defaults = defaults
    }

    func restore() {
        network.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied { Task { @MainActor in self?.localChange() } }
        }
        network.start(queue: DispatchQueue(label: "clip.sync.network"))
        do {
            guard let profile = try store.activeProfile(), let data = try keychain.read(account: profile.profileID) else { return }
            let saved = try JSONDecoder().decode(SyncConnection.self, from: data)
            let transport = try SyncTransport(address: saved.address, token: saved.token)
            engine = try SyncEngine(profile: profile, masterKey: saved.masterKey, transport: transport, store: store)
            self.profile = profile; address = saved.address; connected = true; enabled = try store.isEnabled(profile.profileID)
            lastSuccess = defaults.object(forKey: "clip.sync.lastSuccess." + profile.profileID) as? Date
            refreshCounts(); message = enabled ? "正在同步…" : "同步已暂停"
            if enabled { startLoop() }
        } catch { message = Self.explain(error) }
    }

    func connect(address: String, token: String, password: String) {
        guard !connecting else { return }
        connecting = true; message = "正在校验同步空间…"
        connectionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.connecting = false; self.connectionTask = nil }
            do {
                let transport = try SyncTransport(address: address, token: token)
                let result = try await SyncEngine.connect(transport: transport, password: password)
                try Task.checkCancellation()
                let previous = stopLoop(); await previous?.value
                try Task.checkCancellation()
                let saved = SyncConnection(address: transport.baseURL.absoluteString, token: token.trimmed, masterKey: result.masterKey)
                // One Keychain write holds the complete configuration; invalid passwords never reach it.
                try keychain.write(account: result.profile.profileID, data: SyncJSON.encode(saved))
                try store.activate(result.profile, enabled: true)
                engine = try SyncEngine(profile: result.profile, masterKey: result.masterKey, transport: transport, store: store)
                profile = result.profile; self.address = saved.address; connected = true; enabled = true; lastSuccess = nil
                connectionRevision += 1
                refreshCounts(); startLoop()
            } catch is CancellationError {
                message = enabled ? "连接已取消" : "同步已暂停"
            } catch {
                message = Self.explain(error)
                if enabled && worker == nil { startLoop() }
            }
        }
    }

    func setEnabled(_ value: Bool) {
        if !value { connectionTask?.cancel() }
        guard let profile else { return }
        do {
            try store.setEnabled(value, profileID: profile.profileID)
            enabled = value
            if value { startLoop() } else { _ = stopLoop(); message = "同步已暂停；已有待发送记录会保留" }
            refreshCounts()
        } catch { message = Self.explain(error) }
    }

    func localChange() { refreshCounts(); if enabled { wake?.yield(()) }; onUpdate?() }
    func retry() { if enabled { message = "正在重试…"; wake?.yield(()) } }
    func backfill() {
        guard let profile else { return }
        do { _ = try store.backfill(profile.profileID); localChange() }
        catch { message = Self.explain(error) }
    }
    func toggleLocalOnly(id: Int64) throws {
        guard let item = try store.history.itemByID(id) else { return }
        // A conflict also uses the explicit restore action even when it was never locally excluded.
        let restore = try store.itemStatuses()[item.contentHash] == .conflict
        try store.history.setSyncExcluded(id: id, excluded: restore ? false : !item.syncExcluded)
        localChange()
    }

    func shutdown() { connectionTask?.cancel(); _ = stopLoop(); network.cancel() }

    private func stopLoop() -> Task<Void, Never>? {
        generation += 1
        poller?.cancel(); poller = nil; wake?.finish(); wake = nil
        let previous = worker ?? retiring; previous?.cancel(); worker = nil; retiring = previous
        return previous
    }
    private func startLoop() {
        let previous = stopLoop()
        guard let engine, enabled else { return }
        let currentGeneration = generation
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1)); wake = events.continuation
        worker = Task { [weak self] in
            await previous?.value
            if self?.generation == currentGeneration { self?.retiring = nil }
            for await _ in events.stream {
                guard !Task.isCancelled, let self, self.enabled, self.generation == currentGeneration else { return }
                do {
                    let more = try await engine.cycle()
                    guard !Task.isCancelled, self.generation == currentGeneration else { return }
                    self.refreshCounts()
                    self.lastSuccess = Date()
                    if let profile = self.profile { self.defaults.set(self.lastSuccess, forKey: "clip.sync.lastSuccess." + profile.profileID) }
                    self.message = self.conflicts > 0 ? "有 \(self.conflicts) 条远端删除冲突，本机副本已保留；选中后按 ⌘N 可恢复同步。" : "同步正常"
                    self.onUpdate?()
                    if more { events.continuation.yield(()) }
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, self.generation == currentGeneration else { return }
                    self.refreshCounts(); self.message = Self.explain(error)
                }
            }
        }
        poller = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                events.continuation.yield(())
            }
        }
        events.continuation.yield(())
    }
    private func refreshCounts() {
        guard let profile else { return }
        do { let counts = try store.counts(profile.profileID); pending = counts.pending; conflicts = counts.blocked }
        catch { message = Self.explain(error) }
    }
    static func explain(_ error: Error) -> String {
        if let error = error as? SyncError { return error.localizedDescription }
        if let error = error as? SyncRemoteFailure { return error.localizedDescription }
        if error is CryptoBox.Error { return "内容加密校验失败，同步进度已保留。" }
        if error is URLError { return "暂时无法连接服务器，将在网络恢复后重试。" }
        if error is KeychainStore.Error { return "无法保存或读取系统钥匙串，请解锁钥匙串后重试。" }
        return "同步失败，本机数据和待发送记录已保留。"
    }
}
