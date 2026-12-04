// SPDX-License-Identifier: Apache-2.0
import Foundation
import HomespunCore

/// Presentation only: these facts never authorise an import, proof or removal.
struct BackupStatus: Equatable, Sendable {
    enum Phase: String, Codable, Equatable, Sendable {
        case idle, preparing, uploading, waitingForServer, saving, paused, blocked, done
        var usesDevice: Bool { [.preparing, .uploading, .saving].contains(self) }
    }
    struct Counts: Equatable, Sendable {
        var total = 0
        var originalsSafe = 0
        var copiesSaved = 0
        var kept = 0
        var serverQueued = 0
        var serverProcessing = 0
        var readyToSave = 0
        var failed = 0
        var paused = 0
        var serverVideos = 0
    }
    enum Wait: Equatable, Sendable { case connection, serverBusy, workingSpace, photos }
    struct Problem: Equatable, Sendable {
        enum Action: Equatable, Sendable { case retry, freeUpSpace, openServer, updateServer, review }
        var title: String
        var message: String
        var action: Action?
    }
    var phase: Phase = .idle
    var counts = Counts()
    var current: String?
    var wait: Wait?
    var problem: Problem?
    var isActive: Bool { phase != .idle && phase != .done }
    var isVisible: Bool { isActive || phase == .done }
    fileprivate var currentUntil: Date?
    fileprivate var hadActiveLease = false
    fileprivate var pendingPhase: Phase?
    fileprivate var pendingSince: Date?

    init(phase: Phase = .idle, counts: Counts = Counts(), current: String? = nil,
         wait: Wait? = nil, problem: Problem? = nil) {
        self.phase = phase
        self.counts = counts
        self.current = current
        self.wait = wait
        self.problem = problem
    }
}

struct BackupStatusFacts: Sendable {
    enum Bucket: Equatable, Sendable { case selected, uploading, serverQueued, serverProcessing, readyToSave, saved, kept, failed, paused }
    struct Member: Sendable {
        var bucket: Bucket
        var isVideo = false
        var originalSafe = false
    }
    struct Transient: Sendable {
        var wait: BackupStatus.Wait
        var since: Date
    }
    var members: [Member] = []
    var activeLeases = 0
    var current: String?
    var transient: Transient?
    var problem: BackupStatus.Problem?
    var preparing = false
    var paused = false
    var progressBlocked = false

    static func member(_ operation: BackupStore.Operation, kept: Bool, isVideo: Bool) -> Member {
        let bucket: Bucket
        if operation.delivery == .importedVerified { bucket = .saved }
        else if kept { bucket = .kept }
        else if operation.attention || operation.backup == .blocked || operation.backup == .failed || operation.compact == .failed {
            bucket = .failed
        } else if operation.desired == .cancelled { bucket = .kept }
        else if operation.desired == .paused { bucket = .paused }
        else if operation.backup == .retained {
            if !operation.wantsCompact || operation.compact == .held { bucket = .kept }
            else if operation.compact == .ready { bucket = .readyToSave }
            else if operation.compact == .processing { bucket = .serverProcessing }
            else { bucket = .serverQueued }
        } else if operation.backup == .selected || operation.backup == .preparing { bucket = .selected }
        else { bucket = .uploading }
        return Member(bucket: bucket, isVideo: isVideo, originalSafe: operation.backup == .retained)
    }

    static func derive(_ facts: Self, previous: BackupStatus, now: Date) -> (status: BackupStatus, nextDeadline: Date?) {
        var result = BackupStatus()
        var deadlines: [Date] = []
        result.problem = facts.problem
        result.counts.total = facts.members.count
        for member in facts.members {
            if member.originalSafe || member.bucket == .saved { result.counts.originalsSafe += 1 }
            switch member.bucket {
            case .saved: result.counts.copiesSaved += 1
            case .kept: result.counts.kept += 1
            case .serverQueued: result.counts.serverQueued += 1
            case .serverProcessing: result.counts.serverProcessing += 1
            case .readyToSave: result.counts.readyToSave += 1
            case .failed: result.counts.failed += 1
            case .paused: result.counts.paused += 1
            case .selected, .uploading: break
            }
            if member.isVideo, member.bucket == .serverQueued || member.bucket == .serverProcessing {
                result.counts.serverVideos += 1
            }
        }
        // Receipt handoffs and a retry cannot move the run's displayed progress backwards.
        result.counts.originalsSafe = max(previous.counts.originalsSafe, result.counts.originalsSafe)
        result.counts.copiesSaved = max(previous.counts.copiesSaved, result.counts.copiesSaved)
        let canProgress = facts.members.contains { ![Bucket.failed, .paused, .saved, .kept].contains($0.bucket) }
        if facts.problem != nil && (!canProgress || facts.progressBlocked) {
            result.phase = .blocked
        } else if facts.paused || result.counts.paused > 0 && !canProgress {
            result.phase = .paused
        } else if facts.preparing && facts.members.isEmpty
                    || !facts.members.isEmpty && facts.members.allSatisfy({ $0.bucket == .selected }) {
            result.phase = .preparing
        } else if facts.members.contains(where: { $0.bucket == .selected || $0.bucket == .uploading }) {
            result.phase = .uploading
        } else if result.counts.readyToSave > 0 {
            result.phase = .saving
        } else if result.counts.serverQueued + result.counts.serverProcessing > 0 {
            result.phase = .waitingForServer
        } else if result.counts.failed > 0 && !canProgress {
            result.phase = .blocked
        } else if !facts.members.isEmpty {
            result.phase = .done
        }
        if let transient = facts.transient {
            let deadline = transient.since.addingTimeInterval(5)
            if now >= deadline { result.wait = transient.wait }
            else { deadlines.append(deadline) }
        }
        result.hadActiveLease = facts.activeLeases > 0 && facts.current != nil
        if let current = facts.current, facts.activeLeases > 0 {
            result.current = current
            result.currentUntil = now.addingTimeInterval(2)
        } else if let current = previous.current {
            let deadline = previous.hadActiveLease ? now.addingTimeInterval(2) : previous.currentUntil ?? now
            if now < deadline {
                result.current = current
                result.currentUntil = deadline
                deadlines.append(deadline)
            }
        }
        let candidate = result.phase
        if [.uploading, .waitingForServer, .saving].contains(previous.phase),
           [.waitingForServer, .saving].contains(candidate), candidate != previous.phase {
            let since = previous.pendingPhase == candidate ? previous.pendingSince ?? now : now
            let deadline = since.addingTimeInterval(3)
            if now < deadline {
                result.phase = previous.phase
                result.pendingPhase = candidate
                result.pendingSince = since
                deadlines.append(deadline)
            }
        }
        if !result.isActive { result.current = nil; result.currentUntil = nil; result.wait = nil }
        return (result, deadlines.filter { $0 > now }.min())
    }
}

enum BackupStatusWords {
    static func waitingTitle(_ wait: BackupStatus.Wait?, server: String) -> String? {
        switch wait {
        case .connection: "Waiting for \(server)"
        case .serverBusy: "\(server) is busy"
        default: nil
        }
    }

    static func destination(wait: BackupStatus.Wait?, server: String) -> String {
        waitingTitle(wait, server: server) ?? "Backing up to \(server)"
    }

    static func title(_ status: BackupStatus, server: String) -> String {
        if status.isActive, status.phase != .blocked, status.phase != .paused,
           let waiting = waitingTitle(status.wait, server: server) {
            return waiting
        }
        let counts = status.counts
        switch status.phase {
        case .idle: return "Everything's up to date"
        case .preparing: return "Preparing backup"
        case .uploading: return "Backing up \(min(counts.originalsSafe + 1, counts.total)) of \(counts.total)"
        case .waitingForServer: return "Waiting for \(server) to make compact copies"
        case .saving: return "Saving compact copies to Photos"
        case .paused: return "Paused · \(counts.originalsSafe) of \(counts.total) safe"
        case .blocked: return "Backup needs attention"
        case .done: return "\(counts.originalsSafe) backed up"
        }
    }
    static func detail(_ status: BackupStatus, server: String) -> String {
        if status.phase == .blocked, let problem = status.problem { return problem.message }
        if let wait = status.wait {
            switch wait {
            case .connection: return "Waiting for the connection. Your selection is saved."
            case .serverBusy: return "\(server) is busy; continuing shortly."
            case .workingSpace: return "Waiting for working space as uploads finish."
            case .photos: return "Waiting for Photos."
            }
        }
        let counts = status.counts
        switch status.phase {
        case .preparing: return "Reading \(counts.total) items from Photos"
        case .uploading: return status.current ?? "\(counts.originalsSafe) safe on \(server) · \(counts.copiesSaved) compact copies saved"
        case .waitingForServer:
            let remaining = counts.serverQueued + counts.serverProcessing
            let videos = counts.serverVideos > 0 ? " · \(counts.serverVideos) videos" : ""
            return "Making \(remaining) compact copies (\(counts.serverProcessing) now)\(videos)"
        case .saving: return "\(counts.readyToSave) left · \(counts.copiesSaved) saved"
        case .paused: return "Your selection is saved."
        case .blocked: return status.problem?.message ?? "\(counts.failed) items need review in Activity."
        case .done: return "\(counts.copiesSaved) compact copies saved · \(counts.kept) kept as is"
        case .idle: return ""
        }
    }
}

@MainActor
enum BackupProblemClassifier {
    enum Classified: Equatable { case ignore, wait(BackupStatus.Wait), item, needsPerson(BackupStatus.Problem) }
    static func classify(_ error: any Error, itemFailed: Bool = false, spaceCanFreeItself: Bool = true,
                         waitingSeconds: TimeInterval = 0) -> Classified {
        if AppSettings.isCancellation(error) || (error as? BackupStore.Failure) == .staleOperation { return .ignore }
        if let space = error as? BackupSpaceFailure {
            switch space {
            case .transferLimit: return .ignore
            case .capacityUnavailable, .workingSpaceRequired:
                if spaceCanFreeItself || waitingSeconds < 60 { return .wait(.workingSpace) }
                return .needsPerson(.init(title: "More working space is needed", message: error.localizedDescription, action: .freeUpSpace))
            case .invalidPolicy: break
            }
        }
        if let database = error as? BackupDatabase.Failure, case .sqlite(let code) = database, [5, 6].contains(code & 255) {
            return .wait(.serverBusy)
        }
        if let server = error as? ServerClient.Failure, [429, 503].contains(server.status) { return .wait(.serverBusy) }
        if ServerClient.isTransient(error) { return .wait(.connection) }
        if itemFailed { return .item }
        let action: BackupStatus.Problem.Action
        if let server = error as? ServerClient.Failure, server.status == 401 { action = .openServer }
        else if error is BackupStageFailure || error is BackupStore.Failure { action = .review }
        else if error is BackupDatabase.Failure || error is BackupDatabase.RollbackFailure { action = .review }
        else if let server = error as? ServerClient.Failure,
                server.code == BackupAPI.ErrorCode.unsupportedPreview || server.code == BackupAPI.ErrorCode.historyChanged { action = .updateServer }
        else { action = .retry }
        return .needsPerson(.init(title: "Backup needs attention", message: error.localizedDescription, action: action))
    }
}
