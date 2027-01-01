// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HomespunCore
@testable import HomespunMedia
import Testing
@testable import HomespunServerKit

extension Catalog {
    func substituteBadVideoForTest(_ request: UUID, file: CompactRecord) throws {
        let row = try database.query("SELECT derivative_id, manifest_id FROM backup_requests WHERE id = ?",
                                     [.text(request.uuidString.lowercased())]).first!
        let resource = ServerAPI.CompactResource(role: .video, filename: file.filename, size: file.size, sha256: file.sha256)
        try database.execute("UPDATE backup_derivatives SET files_json = ? WHERE id = ?",
                             [.text(try Self.backupJSON([resource])), .text(row["derivative_id"]!.string!)])
        try refreshBackupRequests(row["manifest_id"]!.string!)
    }

    func derivativeCountForRepairTest() throws -> Int {
        try database.query("SELECT count(*) AS n FROM backup_derivatives").first!["n"]!.int!
    }

    func compactHashCountForRepairTest(_ hash: String) throws -> Int {
        try database.query("SELECT count(*) AS n FROM made_copies WHERE sha256 = ?", [.text(hash)]).first!["n"]!.int!
    }

    func requeueWithEqualDerivativeTimestampsForRepairTest(_ manifest: String) throws {
        try database.execute("UPDATE backup_derivatives SET created_at = '2027-01-01T00:00:00Z' WHERE manifest_id = ?",
                             [.text(manifest)])
        try queueBackupIfComplete(manifest)
        try refreshBackupRequests(manifest)
    }
}

@Test(.enabled(if: ffmpegAvailable), arguments: [
    (false, false, false), (true, false, false), (false, true, false), (true, true, false),
    (false, false, true), (true, false, true),
])
func repairsVideoGeometryWithoutOverwritingOriginalsOrEarlierCopies(versioned: Bool, corruptOriginal: Bool,
                                                                   keepOriginal: Bool) async throws {
    let fixture = try await Fixture()
    try await fixture.test { client, token in
        let seed = fixture.directory.appendingPathComponent("seed.mp4")
        let source = fixture.directory.appendingPathComponent("portrait.mp4")
        try run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=1",
                 "-c:v", "mpeg4", "-q:v", "2", seed.path])
        try run(["ffmpeg", "-v", "error", "-display_rotation", "-90", "-i", seed.path, "-c", "copy", source.path])
        let original = try descriptor(.video, source)
        let bytes = try Data(contentsOf: source)
        var requestID: UUID?
        var oldGeneration: UUID?
        var oldRevision: Int64?
        let bad: URL
        if versioned {
            let capabilities = try await client.call("/api/v2/capabilities", token: token).decode(BackupAPI.Capabilities.self)
            let request = BackupAPI.Request(operationID: UUID(), origin: capabilities.origin,
                manifest: .init(kind: .video, resources: [original]), profile: testProfile)
            let receipt = try await client.call("/api/v2/backup-requests", .post, token: token, json: request)
                .decode(BackupAPI.Receipt.self)
            _ = try await backupTestUpload(client, token: token, receipt: receipt, role: .video, data: bytes)
            try await fixture.server.drainJobs()
            let ready = try await client.call("/api/v2/backup-requests/\(receipt.requestID)", token: token)
                .decode(BackupAPI.Receipt.self)
            oldGeneration = try #require(ready.derivative?.generationID)
            requestID = receipt.requestID
            bad = fixture.server.storage.compact("v2-" + oldGeneration!.uuidString.lowercased())
                .appendingPathComponent("wrong.mp4")
        } else {
            _ = try await fixture.server.catalog.importExisting(assetID: original.sha256, kind: .video, captureDate: nil,
                originals: [.init(role: .video, filename: source.lastPathComponent, size: bytes.count,
                    sha256: original.sha256, sha1: nil, state: .verified, receivedBytes: bytes.count,
                    storedPath: nil, immichAssetID: nil, verifiedAt: Timestamp.string(), externalPath: source.path)],
                copies: [])
            bad = fixture.server.storage.compact(original.sha256).appendingPathComponent("wrong.mp4")
            try FileManager.default.createDirectory(at: bad.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try run(["ffmpeg", "-v", "error", "-i", source.path, "-vf", "scale=320:180,setsar=1",
                 "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "pools=1:frame-threads=1", bad.path])
        let badBytes = try Data(contentsOf: bad)
        let file = CompactRecord(role: .video, filename: bad.lastPathComponent, size: badBytes.count,
                                 sha256: Fingerprint.sha256(of: badBytes), path: fixture.server.storage.relative(bad))
        if let requestID {
            try await fixture.server.catalog.substituteBadVideoForTest(requestID, file: file)
            oldRevision = try await client.call("/api/v2/backup-requests/\(requestID)", token: token)
                .decode(BackupAPI.Receipt.self).revision
        } else {
            try await fixture.server.catalog.storeCompact(original.sha256, [file], deviceCompresses: [],
                                                          state: .imported, message: nil)
        }
        #expect(try await fixture.server.repairVideoGeometry(dryRun: true) == 1)
        #expect(try Data(contentsOf: bad) == badBytes)
        if corruptOriginal {
            let candidate = try #require(try await fixture.server.catalog.videoRepairCandidates(profile: testProfile).first)
            let originalRoot = await fixture.server.originals.root
            let originalURL = candidate.external ? source
                : try #require(OriginalsStore.resolve(candidate.originalPath, in: originalRoot))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: originalURL.path)
            let handle = try FileHandle(forWritingTo: originalURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0]))
            try handle.close()
            await #expect(throws: Compactor.Unprocessable.self) { try await fixture.server.repairVideoGeometry() }
            #expect(try Data(contentsOf: bad) == badBytes)
            #expect(try await fixture.server.catalog.videoRepairCandidates(profile: testProfile).first?.compact.sha256 == file.sha256)
            return
        }
        if keepOriginal {
            let repaired = try await fixture.server.repairVideoGeometry { source, output, _ in
                let copy = try MediaFiles.publishCopy(of: source, to: output)
                return .init(mode: .originalKeptNotSmaller, sha256: copy.sha256, size: copy.size)
            }
            #expect(repaired == 1)
            #expect(try await fixture.server.catalog.compactHashCountForRepairTest(original.sha256) == 0)
        } else {
            #expect(try await fixture.server.repairVideoGeometry() == 1)
        }
        #expect(try await fixture.server.repairVideoGeometry(dryRun: true) == 0)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: bad) == badBytes)
        let repaired: URL
        if let requestID {
            let latest = try await client.call("/api/v2/backup-requests/\(requestID)", token: token)
                .decode(BackupAPI.Receipt.self)
            let derivative = try #require(latest.derivative)
            #expect(derivative.generationID != oldGeneration)
            #expect(latest.revision > oldRevision!)
            #expect(try await fixture.server.catalog.derivativeCountForRepairTest() == 2)
            try await fixture.server.catalog.requeueWithEqualDerivativeTimestampsForRepairTest(latest.version.manifestID)
            let requeued = try await client.call("/api/v2/backup-requests/\(requestID)", token: token)
                .decode(BackupAPI.Receipt.self)
            #expect(requeued.derivative?.generationID == derivative.generationID)
            let old = try await client.call("/api/v2/derivatives/\(oldGeneration!)/resources/video", token: token)
            #expect(old.data == badBytes)
            repaired = fixture.server.storage.compact("v2-" + derivative.generationID.uuidString.lowercased())
                .appendingPathComponent(derivative.resources[0].filename)
        } else {
            let current = try #require(try await fixture.server.catalog.compact(original.sha256).first)
            #expect(current.sha256 != file.sha256)
            repaired = try #require(fixture.server.storage.resolve(current.path))
        }
        let probe = try VideoProbe.read(repaired)
        if keepOriginal {
            #expect(try Data(contentsOf: repaired) == bytes)
        } else {
            #expect(probe.width == 180 && probe.height == 320 && probe.sampleAspectRatio == 1)
        }
        #expect(!probe.needsGeometryRepair(comparedTo: try VideoProbe.read(source)))
        let ownership = try ServerOwnership(dataDirectory: fixture.server.configuration.dataDirectory)
        await #expect(throws: ServerOwnership.Busy.self) { try await fixture.server.repairVideoGeometry() }
        withExtendedLifetime(ownership) {}
    }
}
