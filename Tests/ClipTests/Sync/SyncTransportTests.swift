import XCTest
import Foundation
@testable import Clip

@MainActor
final class SyncTransportTests: XCTestCase {
    private func server(script: String) throws -> (Process, Int) {
        guard ProcessInfo.processInfo.environment["CLIP_SYNC_TEST_SERVER"] != nil else {
            throw XCTSkip("Transport HTTP/TLS tests require the Node interop test environment.")
        }
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "--input-type=module", "-e", script]
        process.standardOutput = out; process.standardError = FileHandle.nullDevice
        try process.run()
        guard let line = String(data: out.fileHandleForReading.availableData, encoding: .utf8),
              let port = Int(line.trimmed), (1...65535).contains(port) else {
            if process.isRunning { process.terminate() }; process.waitUntilExit(); throw SyncError.invalidData
        }
        return (process, port)
    }

    func testRedirectIsRejectedInsteadOfFollowingCredentialedRequest() async throws {
        let (process, port) = try server(script: """
            import http from 'node:http';
            const s=http.createServer((q,r)=>{r.setHeader('Content-Type','application/json');
            if(q.url==='/v1/profile'){r.writeHead(302,{Location:'/target'});r.end(JSON.stringify({error:{code:'REDIRECT',message:'synthetic'}}));}
            else {r.end(JSON.stringify({profile:null}));}});
            s.listen(0,'127.0.0.1',()=>console.log(s.address().port));
            """)
        defer { process.terminate(); process.waitUntilExit() }
        let transport = try SyncTransport(address: "http://127.0.0.1:\(port)", token: String(repeating: "t", count: 32), allowLoopbackHTTP: true)
        do { _ = try await transport.profile(); XCTFail("redirect target must not be followed") }
        catch let error as SyncRemoteFailure { XCTAssertEqual(error.status, 302); XCTAssertEqual(error.code, "REDIRECT") }
    }

    func testUntrustedOriginCertificateIsRejected() async throws {
        guard ProcessInfo.processInfo.environment["CLIP_SYNC_TEST_SERVER"] != nil else { throw XCTSkip("Requires Node interop environment") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("key.pem"), cert = directory.appendingPathComponent("cert.pem")
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=synthetic.invalid", "-keyout", key.path, "-out", cert.path, "-days", "1"]
        openssl.standardOutput = FileHandle.nullDevice; openssl.standardError = FileHandle.nullDevice
        try openssl.run(); openssl.waitUntilExit(); XCTAssertEqual(openssl.terminationStatus, 0)
        let keyPath = String(decoding: try JSONEncoder().encode(key.path), as: UTF8.self)
        let certPath = String(decoding: try JSONEncoder().encode(cert.path), as: UTF8.self)
        let (process, port) = try server(script: """
            import https from 'node:https';import fs from 'node:fs';
            const s=https.createServer({key:fs.readFileSync(\(keyPath)),cert:fs.readFileSync(\(certPath))},(q,r)=>{
            r.setHeader('Content-Type','application/json');r.end(JSON.stringify({profile:null}));});
            s.listen(0,'127.0.0.1',()=>console.log(s.address().port));
            """)
        defer { process.terminate(); process.waitUntilExit() }
        let transport = try SyncTransport(address: "https://127.0.0.1:\(port)", token: String(repeating: "t", count: 32))
        do { _ = try await transport.profile(); XCTFail("untrusted certificate accepted") }
        catch let error as URLError {
            XCTAssertTrue([URLError.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code))
        }
    }
}
