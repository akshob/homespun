// SPDX-License-Identifier: AGPL-3.0-only
#if os(Linux) || os(macOS)
import Foundation
import Testing
@testable import HomespunServerKit

private actor OwnershipSpawnProgress {
    private(set) var started = 0
    func start() { started += 1 }
}

@Test(.timeLimit(.minutes(1)))
func catalogOwnershipReleasesWhileChildrenSpawn() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let progress = OwnershipSpawnProgress()
    try await withThrowingTaskGroup(of: Void.self) { group in
        defer { group.cancelAll() }
        for _ in 0..<3 {
            group.addTask {
                var first = true
                while !Task.isCancelled {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/true")
                    try process.run()
                    process.waitUntilExit()
                    #expect(process.terminationStatus == 0)
                    if first {
                        await progress.start()
                        first = false
                    }
                    await Task.yield()
                }
            }
        }
        while await progress.started < 3 { await Task.yield() }
        for iteration in 0..<20_000 {
            _ = try ServerOwnership(dataDirectory: directory)
            if iteration.isMultiple(of: 100) { await Task.yield() }
        }
    }
}
#endif
