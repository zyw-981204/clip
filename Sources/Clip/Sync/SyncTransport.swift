import Foundation

struct SyncRemoteFailure: Error, Sendable, LocalizedError {
    let status: Int
    let code: String
    let current: SyncRecord?
    let profile: SyncProfile?
    var errorDescription: String? {
        switch code {
        case "UNAUTHORIZED", "FORBIDDEN": "访问密钥无效或没有同步权限。"
        case "QUOTA_EXCEEDED": "服务器同步容量已满，本机内容和待发送记录已保留。"
        case "VERSION_CONFLICT": "条目已改变，正在核对最新状态。"
        case "PROFILE_MISMATCH", "PROFILE_EXISTS": "同步空间已改变，请重新连接。"
        case "CURSOR_AHEAD": "服务器版本落后于本机进度，请核对服务器恢复记录。"
        case "REQUEST_TOO_LARGE": "同步请求过大，本机内容已保留。"
        default: "同步服务暂时不可用（\(status)）。"
        }
    }
}

private final class SyncNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Credentials must never follow redirects, even to another path on the same host.
        completionHandler(nil)
    }
}

final class SyncTransport: Sendable {
    let baseURL: URL
    private let token: String
    private let session: URLSession
    private let delegate = SyncNoRedirect()

    init(address: String, token: String, allowLoopbackHTTP: Bool = false) throws {
        let address = address.trimmed
        guard let url = URL(string: address), let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              (c.path.isEmpty || c.path == "/"), let host = c.host, !host.isEmpty,
              !address.contains("\\"), !address.contains(where: { $0.isWhitespace }),
              c.scheme == "https" || (allowLoopbackHTTP && c.scheme == "http" && host == "127.0.0.1"),
              token.trimmed.range(of: "^[A-Za-z0-9_-]{32,256}$", options: .regularExpression) != nil else { throw SyncError.invalidData }
        baseURL = url; self.token = token.trimmed
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 45
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    private func send(path: String, method: String = "GET", body: Data? = nil,
                      profileID: String? = nil, cursor: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { throw SyncError.invalidData }
        if let cursor { components.queryItems = [URLQueryItem(name: "cursor", value: cursor)] }
        guard let url = components.url else { throw SyncError.invalidData }
        var request = URLRequest(url: url); request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            guard body.count <= 4 * 1024 * 1024 else { throw SyncError.oversized }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let profileID { request.setValue(profileID, forHTTPHeaderField: "X-Clip-Profile-ID") }
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse,
              response.expectedContentLength <= SyncJSON.maxPageBytes,
              response.mimeType == "application/json" else { throw SyncError.invalidData }
        var data = Data()
        for try await byte in bytes {
            guard data.count < SyncJSON.maxPageBytes else { throw SyncError.oversized }
            data.append(byte)
            if data.count % 4096 == 0 { try Task.checkCancellation() }
        }
        if response.statusCode != 200 {
            struct Failure: Decodable { struct Detail: Decodable { let code: String; let message: String }; let error: Detail; let current: SyncRecord?; let profile: SyncProfile? }
            let raw = try SyncJSON.object(JSONSerialization.jsonObject(with: data), keys: ["error", "current", "profile"])
            _ = try SyncJSON.object(raw["error"] as Any, keys: ["code", "message"])
            if let current = raw["current"], !(current is NSNull) { _ = try SyncJSON.object(current, keys: SyncRecord.fields) }
            if let profile = raw["profile"], !(profile is NSNull) { _ = try SyncJSON.object(profile, keys: SyncProfile.fields) }
            let failure: Failure = try SyncJSON.decode(data, keys: ["error", "current", "profile"])
            guard failure.error.code.range(of: "^[A-Z][A-Z0-9_]{0,63}$", options: .regularExpression) != nil else { throw SyncError.invalidData }
            throw SyncRemoteFailure(status: response.statusCode, code: failure.error.code, current: failure.current, profile: failure.profile)
        }
        return data
    }

    func profile() async throws -> SyncProfile? { try decodeProfile(await send(path: "v1/profile")) }
    func createProfile(_ profile: SyncProfile) async throws -> SyncProfile {
        guard let result = try decodeProfile(await send(path: "v1/profile", method: "PUT", body: SyncJSON.encode(profile))) else { throw SyncError.invalidData }
        return result
    }
    private func decodeProfile(_ data: Data) throws -> SyncProfile? {
        let raw = try SyncJSON.object(JSONSerialization.jsonObject(with: data), keys: ["profile"])
        guard let value = raw["profile"] else { throw SyncError.invalidData }
        if value is NSNull { return nil }
        _ = try SyncJSON.object(value, keys: SyncProfile.fields)
        let profile: SyncProfile = try SyncJSON.decode(JSONSerialization.data(withJSONObject: value), keys: SyncProfile.fields)
        try profile.validate(); return profile
    }
    func operate(_ operation: Data) async throws -> SyncAck {
        let data = try await send(path: "v1/operations", method: "POST", body: operation)
        let ack: SyncAck = try SyncJSON.decode(data, keys: ["operationID", "revision"])
        guard SyncJSON.uuid(ack.operationID) else { throw SyncError.invalidData }
        _ = try SyncJSON.revision(ack.revision, allowZero: false)
        return ack
    }
    func changes(profileID: String, cursor: String) async throws -> SyncPage {
        let data = try await send(path: "v1/changes", profileID: profileID, cursor: cursor)
        let raw = try SyncJSON.object(JSONSerialization.jsonObject(with: data), keys: ["profileID", "records", "nextCursor", "hasMore"])
        guard let records = raw["records"] as? [Any], records.count <= 50 else { throw SyncError.invalidData }
        for record in records { _ = try SyncJSON.object(record, keys: SyncRecord.fields) }
        return try SyncJSON.decode(data, keys: ["profileID", "records", "nextCursor", "hasMore"])
    }
}
