// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import Homespun

struct BackupStatusTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test func sequenceWithLeaseGapsNeverHidesProgress() {
        var previous = BackupStatus()
        for step in 0..<106 {
            var members = Array(repeating: BackupStatusFacts.Member(bucket: .uploading, isVideo: true), count: 106)
            for index in 0..<step { members[index] = .init(bucket: .saved, isVideo: index < 60, originalSafe: true) }
            for gap in 0..<2 {
                let facts = BackupStatusFacts(members: members, activeLeases: gap == 0 ? 1 : 0,
                    current: gap == 0 ? "Video · Uploading 40%" : nil)
                let status = BackupStatusFacts.derive(facts, previous: previous,
                    now: start.addingTimeInterval(Double(step) + Double(gap) * 0.1)).status
                #expect(status.isActive && status.counts.total == 106 && status.problem == nil)
                #expect(status.counts.originalsSafe >= previous.counts.originalsSafe)
                #expect(status.counts.copiesSaved >= previous.counts.copiesSaved)
                #expect(status.current == "Video · Uploading 40%")
                previous = status
            }
        }
        let done = BackupStatusFacts.derive(.init(members: Array(repeating: .init(bucket: .saved, originalSafe: true), count: 106)),
            previous: previous, now: start.addingTimeInterval(107)).status
        #expect(done.phase == .done && done.isVisible && done.counts.originalsSafe == 106)
    }

    @Test func waitingAndSavingUseRealServerCounts() {
        let queued = Array(repeating: BackupStatusFacts.Member(bucket: .serverQueued, isVideo: true, originalSafe: true), count: 27)
        let processing = [BackupStatusFacts.Member(bucket: .serverProcessing, isVideo: true, originalSafe: true)]
        let ready = Array(repeating: BackupStatusFacts.Member(bucket: .readyToSave, originalSafe: true), count: 8)
        let saving = BackupStatusFacts.derive(.init(members: queued + processing + ready), previous: .init(), now: start).status
        #expect(saving.phase == .saving && saving.counts.readyToSave == 8)
        let facts = BackupStatusFacts(members: queued + processing + Array(repeating: .init(bucket: .saved, originalSafe: true), count: 8))
        let held = BackupStatusFacts.derive(facts, previous: saving, now: start.addingTimeInterval(1))
        #expect(held.status.phase == .saving && held.nextDeadline == start.addingTimeInterval(4))
        let waiting = BackupStatusFacts.derive(facts, previous: held.status, now: start.addingTimeInterval(4)).status
        #expect(waiting.phase == .waitingForServer && waiting.counts.originalsSafe == 36)
        #expect(BackupStatusWords.detail(waiting, server: "Home Mac").contains("Making 28 compact copies (1 now)"))
        #expect(BackupStatusWords.detail(waiting, server: "Home Mac").contains("28 videos"))
    }

    @Test func anEndedCurrentItemExpiresEvenWhileAnotherLeaseRuns() {
        let members = [BackupStatusFacts.Member(bucket: .uploading), .init(bucket: .uploading)]
        let active = BackupStatusFacts.derive(.init(members: members, activeLeases: 2, current: "Uploading 100%"),
            previous: .init(), now: start).status
        let ended = BackupStatusFacts.derive(.init(members: members, activeLeases: 1),
            previous: active, now: start.addingTimeInterval(1))
        #expect(ended.status.current == "Uploading 100%" && ended.nextDeadline == start.addingTimeInterval(3))
        let stillRunning = BackupStatusFacts.derive(.init(members: members, activeLeases: 1),
            previous: ended.status, now: start.addingTimeInterval(2)).status
        let expired = BackupStatusFacts.derive(.init(members: members, activeLeases: 1),
            previous: stillRunning, now: start.addingTimeInterval(3)).status
        #expect(expired.current == nil && expired.isActive && expired.phase == .uploading)
    }

    @MainActor @Test func transientAndSlotErrorsNeverRed() {
        #expect(BackupProblemClassifier.classify(BackupSpaceFailure.transferLimit) == .ignore)
        for code in [URLError.Code.timedOut, .networkConnectionLost, .notConnectedToInternet] {
            #expect(BackupProblemClassifier.classify(URLError(code)) == .wait(.connection))
        }
        #expect(BackupProblemClassifier.classify(ServerClient.Failure(status: 503, message: "Busy")) == .wait(.serverBusy))
        #expect(BackupProblemClassifier.classify(BackupSpaceFailure.workingSpaceRequired) == .wait(.workingSpace))
        let facts = BackupStatusFacts(members: [.init(bucket: .uploading)],
            transient: .init(wait: .connection, since: start))
        let before = BackupStatusFacts.derive(facts, previous: .init(), now: start.addingTimeInterval(4))
        #expect(before.status.wait == nil && before.status.problem == nil && before.status.isActive)
        #expect(before.nextDeadline == start.addingTimeInterval(5))
        let waiting = BackupStatusFacts.derive(facts, previous: before.status, now: start.addingTimeInterval(5)).status
        #expect(waiting.wait == .connection && waiting.problem == nil && waiting.isActive)
        #expect(BackupStatusWords.title(waiting, server: "polonium") == "Waiting for polonium")
        #expect(BackupStatusWords.destination(wait: waiting.wait, server: "polonium") == "Waiting for polonium")
        var snapshot = StatusSnapshot.sample(now: start)
        snapshot.backupProgress = .init(phase: waiting.phase.rawValue, safe: 0, total: 1, copiesSaved: 0,
            title: BackupStatusWords.title(waiting, server: "polonium"))
        #expect(StatusWords.headline(snapshot, now: start, watch: false) == "Waiting for polonium")
    }

    @MainActor @Test func workingSpaceEscalatesOnlyWhenNothingCanFreeIt() {
        #expect(BackupProblemClassifier.classify(BackupSpaceFailure.workingSpaceRequired,
            spaceCanFreeItself: true, waitingSeconds: 120) == .wait(.workingSpace))
        #expect(BackupProblemClassifier.classify(BackupSpaceFailure.workingSpaceRequired,
            spaceCanFreeItself: false, waitingSeconds: 59) == .wait(.workingSpace))
        guard case .needsPerson(let problem) = BackupProblemClassifier.classify(BackupSpaceFailure.workingSpaceRequired,
            spaceCanFreeItself: false, waitingSeconds: 60) else { Issue.record("A stalled workspace needs a useful action"); return }
        let blocked = BackupStatusFacts.derive(.init(members: [.init(bucket: .selected)], problem: problem, progressBlocked: true),
            previous: .init(), now: start).status
        #expect(blocked.phase == .blocked && blocked.problem?.action == .freeUpSpace)
    }

    @MainActor @Test func permanentFailuresAreRedButItemFailuresStayItemLevel() {
        let error = ServerClient.Failure(status: 500, message: "Persistent failure")
        #expect(BackupProblemClassifier.classify(error, itemFailed: true) == .item)
        guard case .needsPerson(let problem) = BackupProblemClassifier.classify(error) else { Issue.record("A permanent queue failure needs an action"); return }
        let blocked = BackupStatusFacts.derive(.init(problem: problem), previous: .init(), now: start).status
        #expect(blocked.phase == .blocked && blocked.problem?.action == .retry)
        let healthy = BackupStatusFacts.derive(.init(members: [.init(bucket: .failed), .init(bucket: .uploading)]),
            previous: .init(), now: start).status
        #expect(healthy.phase == .uploading && healthy.problem == nil && healthy.counts.failed == 1)
    }

    @Test func shortPhaseReversalsKeepTheUploadingStatus() {
        let uploading = BackupStatusFacts.derive(.init(members: [.init(bucket: .uploading)]), previous: .init(), now: start).status
        let waitingFacts = BackupStatusFacts(members: [.init(bucket: .serverQueued, originalSafe: true)])
        let pending = BackupStatusFacts.derive(waitingFacts, previous: uploading, now: start.addingTimeInterval(1))
        #expect(pending.status.phase == .uploading && pending.nextDeadline == start.addingTimeInterval(4))
        let reversed = BackupStatusFacts.derive(.init(members: [.init(bucket: .uploading)]), previous: pending.status,
            now: start.addingTimeInterval(2)).status
        #expect(reversed.phase == .uploading && reversed.isActive && reversed.counts.originalsSafe == 1)
    }

    @Test func widgetsKeepTheRunInsteadOfReplacingItWithAReachabilityCheck() {
        var snapshot = StatusSnapshot.sample(now: start)
        snapshot.server?.reachable = false
        snapshot.backupProgress = .init(phase: "uploading", safe: 3, total: 6, copiesSaved: 1, title: "Backing up 4 of 6")
        #expect(StatusWords.headline(snapshot, now: start, watch: false) == "Backing up 4 of 6")
        #expect(StatusWords.link(snapshot) == .activity)
        #expect(StatusWords.spoken(snapshot, now: start, watch: true).contains("3 of 6 safe"))
        #expect(StatusStore.decode(StatusStore.encode(snapshot)!) == snapshot)
    }
}
