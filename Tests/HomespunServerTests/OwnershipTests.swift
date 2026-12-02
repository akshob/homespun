// SPDX-License-Identifier: AGPL-3.0-only
#if os(Linux) || os(macOS)
import Foundation
import Testing
@testable import HomespunServerKit

/// Spawns `/usr/bin/true` (macOS has no `/bin/true`) in a loop on dedicated threads: blocking on child processes from Swift's
/// cooperative pool starves every other test on a small (3-core) runner.
private final class SpawnLoops: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var stopped = false
    private var started = 0
    private var failures = 0

    var startedCount: Int { lock.withLock { started } }
    var failureCount: Int { lock.withLock { failures } }
    private var isStopped: Bool { lock.withLock { stopped } }

    func start(_ count: Int) {
        for _ in 0..<count {
            group.enter()
            Thread { [self] in
                defer { group.leave() }
                var first = true
                while !isStopped {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                    do {
                        try process.run()
                        process.waitUntilExit()
                        if process.terminationStatus != 0 { lock.withLock { failures += 1 } }
                    } catch {
                        lock.withLock { failures += 1 }
                        return
                    }
                    if first {
                        first = false
                        lock.withLock { started += 1 }
                    }
                }
            }.start()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        group.wait()
    }
}

@Test(.timeLimit(.minutes(1)))
func catalogOwnershipReleasesWhileChildrenSpawn() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let loops = SpawnLoops()
    loops.start(3)
    defer { loops.stop() }
    let deadline = Date().addingTimeInterval(20)
    while loops.startedCount < 3, loops.failureCount == 0, Date() < deadline { usleep(1_000) }
    try #require(loops.failureCount == 0, "a child process failed to run")
    try #require(loops.startedCount == 3, "the child-process loops didn't start")
    for _ in 0..<20_000 {
        _ = try ServerOwnership(dataDirectory: directory)
    }
    #expect(loops.failureCount == 0)
}
#endif
