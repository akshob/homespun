// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import Homespun

/// One message at a time: the accessory shows the highest state on the ladder (DESIGN §16.4).
@Test func accessoryShowsTheHighestStateOnly() {
    var inputs = AccessoryLadder.Inputs()
    #expect(AccessoryLadder.pick(inputs) == nil)

    inputs.paired = true
    inputs.readyCount = 37
    inputs.readyBytes = 4_200_000_000
    #expect(AccessoryLadder.pick(inputs) == .ready(count: 37, bytes: 4_200_000_000))
    // What the last backup finished with comes before everything else that's ready.
    inputs.finished = (12, 1_400_000_000, ["a"])
    #expect(AccessoryLadder.pick(inputs) == .finished(count: 12, bytes: 1_400_000_000, originals: ["a"]))
    // Almost full, with something real to free, outranks a finished backup.
    inputs.phoneFreeBytes = 1_000_000_000
    #expect(AccessoryLadder.pick(inputs) == .almostFull(bytes: 4_200_000_000))
    // A reachability check cannot replace a saved, progressing run.
    let status = BackupStatus(phase: .uploading, counts: .init(total: 12, originalsSafe: 3), current: "Uploading 40%")
    inputs.backingUp = status
    let finishedOffer = AccessoryLadder.Offer(count: 12, bytes: 1_400_000_000, originals: ["a"])
    #expect(AccessoryLadder.pick(inputs) == .backingUp(status, server: "your server", offer: finishedOffer))
    inputs.finished = nil
    #expect(AccessoryLadder.pick(inputs) == .backingUp(status, server: "your server",
        offer: .init(count: 37, bytes: 4_200_000_000, originals: nil)))
    inputs.readyCount = 0
    #expect(AccessoryLadder.pick(inputs) == .backingUp(status, server: "your server", offer: nil))
    inputs.unreachable = "Home Mac"
    #expect(AccessoryLadder.pick(inputs) == .backingUp(status, server: "your server", offer: nil))
    // Not paired: an unreachable name means nothing.
    inputs.paired = false
    #expect(AccessoryLadder.pick(inputs) == .backingUp(status, server: "your server", offer: nil))

    // New since the last backup: only with at least 50 items and 3 days, and nothing more urgent.
    var calm = AccessoryLadder.Inputs()
    calm.paired = true
    calm.newSinceBackup = (49, 5)
    #expect(AccessoryLadder.pick(calm) == nil)
    calm.newSinceBackup = (312, 2)
    #expect(AccessoryLadder.pick(calm) == nil)
    calm.newSinceBackup = (312, 3)
    #expect(AccessoryLadder.pick(calm) == .newPhotos(count: 312))
    // Not almost full when there's little to free: iOS warns already.
    calm.phoneFreeBytes = 100_000_000
    calm.readyBytes = 100_000_000
    calm.readyCount = 2
    #expect(AccessoryLadder.pick(calm) == .ready(count: 2, bytes: 100_000_000))
}

/// The Premium moment: once, after real value (1 GB freed) and repeated manual backups.
@Test func premiumMomentWaitsForRealValue() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400
    let twoDays = [now.addingTimeInterval(-3 * day), now.addingTimeInterval(-1 * day)]
    #expect(Journey.premiumMomentDue(owned: false, freedBytes: 1_200_000_000, manualBackupDays: twoDays, dismissed: false, now: now))
    #expect(!Journey.premiumMomentDue(owned: true, freedBytes: 1_200_000_000, manualBackupDays: twoDays, dismissed: false, now: now))
    #expect(!Journey.premiumMomentDue(owned: false, freedBytes: 900_000_000, manualBackupDays: twoDays, dismissed: false, now: now))
    #expect(!Journey.premiumMomentDue(owned: false, freedBytes: 1_200_000_000, manualBackupDays: twoDays, dismissed: true, now: now))
    // Two backups on one day, or one of them too long ago, isn't a habit yet.
    #expect(!Journey.premiumMomentDue(owned: false, freedBytes: 2_000_000_000, manualBackupDays: [now, now], dismissed: false, now: now))
    #expect(!Journey.premiumMomentDue(owned: false, freedBytes: 2_000_000_000,
                                      manualBackupDays: [now.addingTimeInterval(-20 * day), now], dismissed: false, now: now))
}

/// Get Started (T5): never in the session that finished setup, gone once space is freed or it's closed.
@MainActor @Test func getStartedWaitsForTheNextSessionAndCloses() {
    let defaults = UserDefaults(suiteName: "journey-\(UUID().uuidString)")!
    let log = JourneyLog(defaults: defaults)
    log.sessionStarted()
    log.setupFinished()
    #expect(!log.getStartedDue(freedBytes: 0))
    log.sessionStarted()
    #expect(log.getStartedDue(freedBytes: 0))
    #expect(!log.getStartedDue(freedBytes: 84_000_000))
    log.getStartedClosed = true
    #expect(!JourneyLog(defaults: defaults).getStartedDue(freedBytes: 0))
}
