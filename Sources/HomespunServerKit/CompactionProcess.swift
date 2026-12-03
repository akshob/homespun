// SPDX-License-Identifier: AGPL-3.0-only
#if os(Linux) || os(macOS)
import Foundation
import HomespunCore
import HomespunMedia

/// Native codecs live in a killable child when used by the server, not in the HTTP process.
/// The child only sees verified cache snapshots and its unique, unpublished output directory.
enum CompactionProcess {
    private struct Request: Codable {
        var profile: CompressionProfile
        var kind: ServerAPI.AssetKind
        var sources: [Role: URL]
        var baseName: String
    }
    private struct Response: Codable {
        var outcome: Compactor.Outcome?
        var unprocessable: String?
    }

    static func compact(executable: URL, profile: CompressionProfile, kind: ServerAPI.AssetKind,
                        sources: [Role: URL], baseName: String, directory: URL,
                        cancellation: MediaProcessCancellation) async throws -> Compactor.Outcome {
        let root = directory.deletingLastPathComponent().deletingLastPathComponent()
        let request = directory.appendingPathComponent(".request.json")
        let response = directory.appendingPathComponent(".response.json")
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: response)
        }
        try JSONEncoder().encode(Request(profile: profile, kind: kind, sources: sources, baseName: baseName)).write(to: request)
        try await withTaskCancellationHandler {
            try await detached {
                try cancellation.run {
                    try MediaProcessCancellation.run(executable: executable,
                        arguments: ["_compact", request.path, "--data", root.path])
                }
            }
        } onCancel: { cancellation.cancel() }
        let result = try JSONDecoder().decode(Response.self, from: Data(contentsOf: response))
        if let message = result.unprocessable { throw Compactor.Unprocessable(description: message) }
        guard let outcome = result.outcome else { throw CocoaError(.fileReadCorruptFile) }
        return outcome
    }

    /// Handled before server construction: no catalog, ownership lease, listener or user settings.
    static func run(request: URL, data: URL) async throws {
        let storage = Storage(root: data)
        let directory = request.deletingLastPathComponent()
        guard request.lastPathComponent == ".request.json",
              directory.deletingLastPathComponent().resolvingSymlinksInPath() == storage.compactRoot.resolvingSymlinksInPath() else {
            throw CocoaError(.fileReadNoPermission)
        }
        let work = try JSONDecoder().decode(Request.self, from: Data(contentsOf: request))
        guard !work.sources.isEmpty, work.sources.values.allSatisfy({
            $0.resolvingSymlinksInPath().path.hasPrefix(storage.cacheRoot.resolvingSymlinksInPath().path + "/")
        }) else { throw CocoaError(.fileReadNoPermission) }
        let result: Response
        do {
            // No executable: the child performs the encode itself, never recursively forks.
            let outcome = try await Compactor(profile: work.profile).encodeIsolated(
                kind: work.kind, sources: work.sources, baseName: work.baseName, into: directory)
            result = Response(outcome: outcome)
        } catch let error as Compactor.Unprocessable {
            result = Response(unprocessable: error.description)
        }
        try JSONEncoder().encode(result).write(to: directory.appendingPathComponent(".response.json"), options: .atomic)
    }
}
#endif
