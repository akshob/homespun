// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HomespunCore
import HomespunMedia

struct VideoRepairCandidate: Sendable {
    var asset: String
    var derivative: String?
    var manifest: String?
    var recipe: String?
    var generation: Int64?
    var filesJSON: String?
    var original: ServerAPI.ResourceDescriptor
    var originalPath: String
    var external: Bool
    var compact: CompactRecord
    var profile: CompressionProfile
}

extension Catalog {
    func videoRepairCandidates(profile: CompressionProfile) throws -> [VideoRepairCandidate] {
        var result: [VideoRepairCandidate] = []
        for row in try database.query("""
            SELECT d.*, m.asset_id, m.manifest_json,
              (SELECT recipe_json FROM backup_requests r WHERE r.derivative_id = d.id LIMIT 1) AS recipe_json
            FROM backup_derivatives d JOIN backup_manifests m ON m.id = d.manifest_id
            WHERE m.kind = 'video' AND EXISTS(SELECT 1 FROM backup_requests r WHERE r.derivative_id = d.id)
            """) {
            let manifest = try Self.backupDecode(BackupAPI.Manifest.self, row["manifest_json"]!.string!)
            let files = try Self.backupDecode([ServerAPI.CompactResource].self, row["files_json"]!.string!)
            let objects = try backupObjects(row["manifest_id"]!.string!)
            guard manifest.resources.count == 1, let original = manifest.resources.first, original.role == .video,
                  objects.count == 1, let path = objects.first?.path,
                  files.count == 1, let file = files.first, file.role == .video,
                  let id = row["id"]?.string, UUID(uuidString: id) != nil,
                  file.filename == Storage.sanitized(file.filename) else {
                throw Compactor.Unprocessable(description: "Video repair needs one complete, retained video resource.")
            }
            let recipe = try Self.backupDecode(BackupAPI.Recipe.self, row["recipe_json"]!.string!)
            result.append(.init(asset: row["asset_id"]!.string!, derivative: id,
                manifest: row["manifest_id"]!.string!, recipe: row["recipe_id"]!.string!,
                generation: Int64(row["generation"]!.int!), filesJSON: row["files_json"]!.string!,
                original: original, originalPath: path, external: false,
                compact: .init(role: .video, filename: file.filename, size: file.size, sha256: file.sha256,
                               path: "compact/v2-\(id)/\(file.filename)"), profile: recipe.profile))
        }
        for row in try database.query("""
            SELECT c.asset_id FROM compact c JOIN assets a ON a.id = c.asset_id
            WHERE a.kind = 'video' AND a.trashed_at IS NULL AND a.purging = 0 AND c.role = 'video'
            """) {
            let asset = row["asset_id"]!.string!
            let originals = try resources(asset)
            let files = try compact(asset)
            guard originals.count == 1, let original = originals.first, original.role == .video,
                  original.state == .verified, let path = original.externalPath ?? original.storedPath,
                  files.count == 1, let file = files.first, file.role == .video else {
                throw Compactor.Unprocessable(description: "Legacy video repair needs one verified original.")
            }
            result.append(.init(asset: asset, original: .init(role: .video, filename: original.filename,
                size: original.size, sha256: original.sha256), originalPath: path, external: original.externalPath != nil,
                compact: file, profile: profile))
        }
        return result
    }

    func publishVideoRepair(_ candidate: VideoRepairCandidate, output: UUID, file: CompactRecord) throws {
        try database.transaction {
            if let old = candidate.derivative, let manifest = candidate.manifest,
               let recipe = candidate.recipe, let generation = candidate.generation {
                guard try database.query("SELECT files_json FROM backup_derivatives WHERE id = ?", [.text(old)])
                    .first?["files_json"]?.string == candidate.filesJSON else { throw CancellationError() }
                let resources = [ServerAPI.CompactResource(role: file.role, filename: file.filename,
                                                           size: file.size, sha256: file.sha256)]
                let id = output.uuidString.lowercased()
                try database.execute("""
                    INSERT INTO backup_derivatives(id, manifest_id, recipe_id, generation, files_json,
                        device_compresses_json, created_at) VALUES(?, ?, ?, ?, ?, '[]', ?)
                    """, [.text(id), .text(manifest), .text(recipe), .integer(generation),
                           .text(try Self.backupJSON(resources)), .text(Timestamp.string())])
                try database.execute("UPDATE backup_requests SET derivative_id = ? WHERE derivative_id = ?",
                                     [.text(id), .text(old)])
                try refreshBackupRequests(manifest)
            } else {
                let changed = try database.query("SELECT sha256, path FROM compact WHERE asset_id = ? AND role = 'video'",
                                                 [.text(candidate.asset)]).first
                guard changed?["sha256"]?.string == candidate.compact.sha256,
                      changed?["path"]?.string == candidate.compact.path else { throw CancellationError() }
                try database.execute("""
                    UPDATE compact SET filename = ?, size = ?, sha256 = ?, path = ? WHERE asset_id = ? AND role = 'video'
                    """, [.text(file.filename), .integer(Int64(file.size)), .text(file.sha256),
                           .text(file.path), .text(candidate.asset)])
            }
            if file.sha256 != candidate.original.sha256 {
                try database.execute("""
                    INSERT OR IGNORE INTO made_copies(sha256, asset_id, role, created_at, sha1) VALUES(?, ?, 'video', ?, ?)
                    """, [.text(file.sha256), .text(candidate.asset), .text(Timestamp.string()), file.sha1.sqlValue])
            }
        }
    }
}

extension HomespunServer {
    /// Offline maintenance only. Every old derivative remains available by its original identity.
    public func repairVideoGeometry(dryRun: Bool = false,
                                    progress: @Sendable (String) -> Void = { _ in }) async throws -> Int {
        try await repairVideoGeometry(dryRun: dryRun, progress: progress) { source, output, profile in
            #if os(Linux) || os(macOS)
            try await detached { try FFmpegVideoCompressor(profile: profile).compress(input: source, output: output) }
            #else
            throw CocoaError(.featureUnsupported)
            #endif
        }
    }

    func repairVideoGeometry(dryRun: Bool = false, progress: @Sendable (String) -> Void = { _ in },
                             encode: @Sendable (URL, URL, CompressionProfile) async throws -> VideoCompressionResult) async throws -> Int {
        #if os(Linux) || os(macOS)
        let ownership = try ServerOwnership(dataDirectory: configuration.dataDirectory)
        defer { withExtendedLifetime(ownership) {} }
        try await originals.refreshRoot(catalog: catalog)
        let candidates = try await catalog.videoRepairCandidates(profile: configuration.profile)
        var repaired = 0
        for candidate in candidates {
            try Task.checkCancellation()
            let root = await originals.root
            let source: URL
            if candidate.external {
                source = URL(fileURLWithPath: candidate.originalPath)
            } else {
                guard let resolved = OriginalsStore.resolve(candidate.originalPath, in: root) else {
                    throw Compactor.Unprocessable(description: "An original has an unsafe path.")
                }
                source = resolved
            }
            guard let compact = storage.resolve(candidate.compact.path) else {
                throw Compactor.Unprocessable(description: "A compact video has an unsafe path.")
            }
            let before = try await detached { try VideoProbe.read(source) }
            let current = try await detached { try VideoProbe.read(compact) }
            guard current.needsGeometryRepair(comparedTo: before) else { continue }
            progress("\(dryRun ? "Would repair" : "Repairing") video \(candidate.asset.prefix(12))")
            if dryRun { repaired += 1; continue }
            let output = UUID()
            let cache = storage.cache("geometry-" + output.uuidString.lowercased())
            let directory = storage.compact("v2-" + output.uuidString.lowercased())
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: cache) }
            let copy = cache.appendingPathComponent(Storage.sanitized(candidate.original.filename))
            let copied = try await detached { try Fingerprint.copy(from: source, to: copy) }
            guard copied.sha256 == candidate.original.sha256, copied.size == candidate.original.size else {
                throw Compactor.Unprocessable(description: "An original failed verification; no repair was published.")
            }
            let old = try await detached { try Fingerprint.digests(of: compact) }
            guard old.sha256 == candidate.compact.sha256, old.size == candidate.compact.size else {
                throw Compactor.Unprocessable(description: "The old compact video changed; no repair was published.")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var published = false
            defer { if !published { try? FileManager.default.removeItem(at: directory) } }
            let resultURL = directory.appendingPathComponent(Storage.sanitized(candidate.original.filename))
            let result = try await encode(copy, resultURL, candidate.profile)
            guard result.mode != .originalKeptHeld else {
                throw Compactor.Unprocessable(description: "This video needs an unvalidated conversion; originals and old copies were retained.")
            }
            var file = CompactRecord(role: .video, filename: resultURL.lastPathComponent,
                size: result.size, sha256: result.sha256, path: resultURL.path)
            if result.mode == .originalKeptNotSmaller {
                guard result.sha256 == candidate.original.sha256, result.size == candidate.original.size else {
                    throw Compactor.Unprocessable(description: "The kept original did not match its verified identity.")
                }
                progress("Keeping original quality for video \(candidate.asset.prefix(12)); a smaller correction was not available.")
            }
            let after = try await detached { try VideoProbe.read(resultURL) }
            guard !after.needsGeometryRepair(comparedTo: before) else {
                throw Compactor.Unprocessable(description: "The repaired video still has invalid geometry.")
            }
            let verified = try await detached { try Fingerprint.digests(of: resultURL) }
            let original = try await detached { try Fingerprint.digests(of: source) }
            guard verified.sha256 == file.sha256, verified.size == file.size,
                  original.sha256 == candidate.original.sha256, original.size == candidate.original.size else {
                throw Compactor.Unprocessable(description: "Video bytes changed during repair.")
            }
            file.sha1 = verified.sha1
            try BackupDurability.publish(resultURL, root: storage.root)
            try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: resultURL.path)
            file.path = storage.relative(resultURL)
            let audit = storage.root.appendingPathComponent("video-repair-" + output.uuidString.lowercased() + ".json")
            let record = ["asset": candidate.asset, "previous_sha256": candidate.compact.sha256,
                          "previous_path": candidate.compact.path, "previous_generation": candidate.derivative ?? "",
                          "replacement_sha256": file.sha256, "replacement_path": file.path,
                          "replacement_generation": output.uuidString.lowercased(), "replacement_mode": result.mode.rawValue]
            try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]).write(to: audit, options: .atomic)
            try await catalog.publishVideoRepair(candidate, output: output, file: file)
            published = true
            repaired += 1
        }
        return repaired
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}
