// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HomespunCore
@testable import HomespunMedia
import Testing
@testable import HomespunServerKit

private actor CancellationObservation {
    var started = false
    var stopped = false
    func hang() async throws -> Compactor.Outcome {
        started = true
        do {
            try await Task.sleep(for: .seconds(600))
            throw Compactor.Unprocessable(description: "unexpected encoder completion")
        } catch {
            stopped = true
            throw error
        }
    }
    func waitUntilStarted() async throws {
        while !started { try await Task.sleep(for: .milliseconds(5)) }
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
func hangingCompactionsAreCancelledWithoutPublishing(versioned: Bool, shutdown: Bool) async throws {
    let fixture = try await Fixture()
    try await fixture.test { client, token in
        let bytes = Data("deadline-original".utf8), hash = Fingerprint.sha256(of: bytes)
        let observation = CancellationObservation()
        let compactor = Compactor(profile: testProfile, encoder: { _, _, _, directory in
            try Data("incomplete".utf8).write(to: directory.appendingPathComponent("partial.jpg"))
            return try await observation.hang()
        }, deadline: shutdown ? .seconds(600) : .milliseconds(100))
        var receipt: BackupAPI.Receipt?
        if versioned {
            let (_, registered) = try await backupTestRequest(client, token: token, data: bytes, compact: true)
            receipt = registered
            _ = try await backupTestUpload(client, token: token, receipt: registered, data: bytes)
        } else {
            _ = try await client.call("/api/v1/assets", .post, token: token,
                json: ServerAPI.RegisterAssetRequest(kind: .photo, captureDate: nil, resources: [
                    .init(role: .photo, filename: "original.jpg", size: bytes.count, sha256: hash)
                ]))
            _ = try await client.call("/api/v1/assets/\(hash)/resources/photo?offset=0", .put, token: token, body: bytes)
        }
        let server = fixture.server
        let start = ContinuousClock.now
        let worker = Task {
            if versioned {
                return try await BackupWorker(lane: "photo", catalog: server.catalog, storage: server.storage,
                    originals: server.originals, budget: server.budget, logger: server.logger,
                    minimumFreeBytes: 0, compactor: compactor).runNext()
            }
            return try await JobRunner(catalog: server.catalog, storage: server.storage, originals: server.originals,
                compactor: compactor, immichState: server.immichState, hub: server.hub,
                logger: server.logger, budget: server.budget).runNext()
        }
        defer { worker.cancel() }
        try await observation.waitUntilStarted()
        if shutdown {
            worker.cancel()
            await #expect(throws: CancellationError.self) { try await worker.value }
        } else {
            #expect(try await worker.value)
            if let receipt {
                let retry = try await client.call("/api/v2/backup-requests/\(receipt.requestID)", token: token)
                    .decode(BackupAPI.Receipt.self)
                #expect(retry.compact == .queued && retry.retention == .permanent && retry.derivative == nil)
                #expect(retry.message?.contains("deadline") == true)
            } else {
                #expect(try await server.catalog.jobStatus(JobRunner.compress, assetID: hash) == "retry_wait")
                #expect(try await server.catalog.asset(hash)?.state == .queued)
            }
        }
        #expect(await observation.stopped)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(try FileManager.default.contentsOfDirectory(atPath: server.storage.compactRoot.path).isEmpty)
        if !versioned {
            #expect(try await server.catalog.compact(hash).isEmpty)
            #expect(try await client.call("/api/v1/assets/\(hash)/original/photo", token: token).data == bytes)
        }
    }
}

@Test(.timeLimit(.minutes(1)))
func compactionDeadlineKillsAndJoinsABlockedProcess() async throws {
    let cancellation = MediaProcessCancellation()
    let process = Task {
        try await withTaskCancellationHandler {
            try await detached {
                try cancellation.run {
                    try MediaProcessCancellation.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["600"])
                }
            }
        } onCancel: { cancellation.cancel() }
    }
    defer { process.cancel() }
    // Measure cancellation of a running child, not Foundation launch/executor contention.
    while cancellation.processID == nil { try await Task.sleep(for: .milliseconds(10)) }
    let start = ContinuousClock.now
    await #expect(throws: CompactionDeadline.Exceeded.self) {
        try await CompactionDeadline.run(for: .milliseconds(250)) {
            try await withTaskCancellationHandler {
                try await process.value
            } onCancel: { process.cancel() }
        }
    }
    #expect(cancellation.processID == nil)
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test(.enabled(if: ffmpegAvailable), .timeLimit(.minutes(2)))
func isolatedLivePhotoCompactionPublishesOnlyVerifiedFiles() async throws {
    let fixture = try await Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let cache = fixture.server.storage.cache(UUID().uuidString)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
    let photo = cache.appendingPathComponent("photo.jpg"), motion = cache.appendingPathComponent("motion.mov")
    let directory = fixture.server.storage.compact(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let executable = URL(fileURLWithPath: ".build/debug/homespun-server")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path))
    let cancellation = MediaProcessCancellation()
    let result = try await withThrowingTaskGroup(of: Compactor.Outcome.self) { group in
        group.addTask {
            compactionPhase("generating Live Photo fixture")
            let media = try await Media.make(in: fixture.directory)
            compactionPhase("fixture ready")
            try FileManager.default.copyItem(at: media.photo, to: photo)
            try FileManager.default.copyItem(at: media.motion, to: motion)
            compactionPhase("starting isolated encode")
            let result = try await Compactor(profile: testProfile, deadline: .seconds(45),
                executable: executable, processCancellation: cancellation).compact(
                kind: .livePhoto, sources: [.photo: photo, .pairedVideo: motion], baseName: "photo.jpg", into: directory)
            compactionPhase("isolated encode joined")
            return result
        }
        group.addTask {
            try await Task.sleep(for: .seconds(30))
            let child = cancellation.processID
            let pid = child ?? ProcessInfo.processInfo.processIdentifier
            compactionPhase(child == nil ? "fixture or launch still pending; sampling test process"
                            : "still waiting for isolated child \(pid)")
            #if os(macOS)
            let sample = fixture.directory.appendingPathComponent("compaction-sample.txt")
            do {
                try await detached {
                    try MediaProcessCancellation.run(executable: URL(fileURLWithPath: "/usr/bin/sample"),
                        arguments: [String(pid), "5", "-file", sample.path])
                    FileHandle.standardError.write(try Data(contentsOf: sample))
                }
            } catch {
                compactionPhase("stack sample unavailable")
            }
            #endif
            try await Task.sleep(for: .seconds(600))
            throw CancellationError()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
    #expect(result.state == .ready && Set(result.files.map(\.role)) == Set(liveCompactRoles))
    #expect(result.deviceCompresses == liveDeviceCompresses)
    for file in result.files {
        let checked = try Fingerprint.digests(of: URL(fileURLWithPath: file.path))
        #expect(checked.sha256 == file.sha256 && checked.size == file.size)
    }

    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        == result.files.map(\.filename).sorted())
}

private func compactionPhase(_ phase: String) {
    FileHandle.standardError.write(Data("Isolated compaction test: \(phase)\n".utf8))
}
