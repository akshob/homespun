// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HomespunCore
import Hummingbird
import HummingbirdTesting
import Testing
@testable import HomespunServerKit

private actor EncoderGate {
    var entered = false
    var released = false
    func wait() async throws {
        entered = true
        while !released { try await Task.sleep(for: .milliseconds(10)) }
    }
    func waitUntilEntered() async throws {
        while !entered { try await Task.sleep(for: .milliseconds(10)) }
    }
    func release() { released = true }
}

private func runner(_ server: HomespunServer, compactor: Compactor) -> JobRunner {
    JobRunner(catalog: server.catalog, storage: server.storage, originals: server.originals,
              compactor: compactor, immichState: server.immichState, hub: server.hub,
              logger: server.logger, budget: server.budget)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func legacyRequestsRemainResponsiveDuringCompaction(changeGeneration: Bool) async throws {
    let fixture = try await Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let app = Application(router: fixture.server.testRouter(),
                          configuration: .init(address: .hostname("localhost", port: 0)))
    try await app.test(.live) { client in
        let token = try await fixture.pair(client)
        let bytes = Data("verified original".utf8), compact = Data("compact".utf8)
        let hash = Fingerprint.sha256(of: bytes)
        let request = ServerAPI.RegisterAssetRequest(kind: .photo, captureDate: nil, resources: [
            .init(role: .photo, filename: "original.jpg", size: bytes.count, sha256: hash)
        ])
        #expect(try await client.call("/api/v1/assets", .post, token: token, json: request).status == .created)
        #expect(try await client.call("/api/v1/assets/\(hash)/resources/photo?offset=0",
                                      .put, token: token, body: bytes).status == .ok)
        let gate = EncoderGate()
        let worker = runner(fixture.server, compactor: .init(profile: testProfile, encoder: { _, _, _, directory in
            let file = directory.appendingPathComponent("compact.jpg")
            try compact.prefix(1).write(to: file)
            try await gate.wait()
            try compact.write(to: file)
            return .init(files: [.init(role: .photo, filename: file.lastPathComponent, size: compact.count,
                                      sha256: Fingerprint.sha256(of: compact), path: file.path)],
                         deviceCompresses: [], state: .ready, message: nil)
        }))
        let encoding = Task { try await worker.runNext() }
        defer { encoding.cancel() }
        try await gate.waitUntilEntered()
        let start = ContinuousClock.now
        let status = try await client.call("/api/v1/assets", .post, token: token, json: request)
            .decode(ServerAPI.AssetStatus.self)
        #expect(status.state == .compressing && status.compact.isEmpty)
        #expect(try await client.call("/api/v1/assets/\(hash)", token: token)
            .decode(ServerAPI.AssetStatus.self).state == .compressing)
        #expect(try await client.call("/api/v1/assets/\(hash)/verify", .post, token: token)
            .decode(ServerAPI.Verification.self).resources.allSatisfy(\.verified))
        #expect(try await client.call("/api/v1/assets/\(hash)/original/photo", token: token).data == bytes)
        #expect(try await client.call("/api/v1/assets/\(hash)/compact/photo", token: token).status == .notFound)
        #expect(try await client.call("/api/v1/assets/\(hash)/imported", .post, token: token).status == .conflict)
        #expect(try await client.call("/api/v1/assets/\(hash)/resources/photo?offset=0",
                                      .put, token: token, body: bytes).status == .ok)
        // v2 admission must remain independent of a legacy encode of the same original.
        let (_, receipt) = try await backupTestRequest(client, token: token, data: bytes)
        #expect(try await client.call("/api/v2/backup-requests/\(receipt.requestID)", token: token).status == .ok)
        #expect(ContinuousClock.now - start < .seconds(5))
        if changeGeneration {
            let edited = Data("new edit".utf8)
            var changed = request
            changed.resources.append(.init(role: .fullSizePhoto, filename: "edit.jpg", size: edited.count,
                                           sha256: Fingerprint.sha256(of: edited)))
            #expect(try await client.call("/api/v1/assets", .post, token: token, json: changed).status == .ok)
        }
        await gate.release()
        if changeGeneration {
            await #expect(throws: CancellationError.self) { try await encoding.value }
            #expect(try await fixture.server.catalog.compact(hash).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.server.storage.compactRoot.path).isEmpty)
        } else {
            #expect(try await encoding.value)
            let ready = try await client.call("/api/v1/assets/\(hash)", token: token).decode(ServerAPI.AssetStatus.self)
            #expect(ready.state == .ready && ready.compact.count == 1)
            #expect(try await client.call("/api/v1/assets/\(hash)/compact/photo", token: token).data == compact)
            #expect(try await client.call("/api/v1/assets/\(hash)/imported", .post, token: token).status == .ok)
        }
    }
}
