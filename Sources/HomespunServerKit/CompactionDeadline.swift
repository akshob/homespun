// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HomespunCore
import HomespunMedia
#if os(macOS)
import AVFoundation
#endif

enum CompactionDeadline {
    struct Exceeded: Error {}

    /// Two minutes minimum; twenty seconds per source second plus one second per MiB.
    /// Includes encoding, full decode and verification, with room for slow storage/VMs.
    static func allowance(duration: Double, bytes: Int64) -> Duration {
        .seconds(max(120, 20 * (duration.isFinite ? max(0, duration) : 0) + Double(bytes) / 1_048_576))
    }

    static func run<T: Sendable>(for timeout: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                let result = try await body()
                try Task.checkCancellation()
                return result
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Exceeded()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    static func allowance(kind: ServerAPI.AssetKind, sources: [Role: URL]) async throws -> Duration {
        let bytes = try StorageBytes.sum(sources.values.map { try JobRunner.size(of: $0) })
        let motion = sources[.fullSizePairedVideo] ?? sources[.pairedVideo]
        let video = sources[.fullSizeVideo] ?? sources[.video]
        guard let source = kind == .livePhoto ? motion : kind == .video ? video : nil else {
            return allowance(duration: 0, bytes: bytes)
        }
        // Probing is media work too; a corrupt movie must not hang before its watchdog starts.
        let duration = try await run(for: .seconds(30)) {
            if Tools.path("ffprobe") != nil {
                return try await detached { try VideoProbe.read(source).containerDuration ?? 0 }
            }
            #if os(macOS)
            return try await AVURLAsset(url: source).load(.duration).seconds
            #else
            return 0.0
            #endif
        }
        return allowance(duration: duration, bytes: bytes)
    }
}
