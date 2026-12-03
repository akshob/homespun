// SPDX-License-Identifier: Apache-2.0
import Foundation
import HomespunCore
import HomespunMedia
import HomespunTestSupport
import Observation
import Photos
import Synchronization
import Testing
import UIKit
@testable import Homespun

/// Try the Demo's pretend server and sample library: the whole backup, free up and restore cycle runs
/// through `ServerClient` against `DemoServer`, with the same outcome every time, and the demo's records
/// stay in its own folder and settings.
@MainActor @Suite(.serialized) struct DemoModeTests {
    /// A demo in a folder of its own, its server answering at once, and its question answered by `answer`.
    @MainActor final class Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("demo-\(UUID().uuidString)")
        let settingsName = "demo-test-\(UUID().uuidString)"
        let session: DemoSession
        let media: URL
        let ownsMedia: Bool
        let ledger: CompactLedger
        let asked = Asked()

        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var questions: [DemoLibrary.Question] = []
            var answer = true
            func ask(_ question: DemoLibrary.Question) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                questions.append(question)
                return answer
            }
            var all: [DemoLibrary.Question] { lock.withLock { questions } }
        }

        static func make(processingDelay: (@Sendable (ServerAPI.AssetKind) -> TimeInterval)? = nil) async throws -> Fixture {
            Fixture(media: try await DemoTestMedia.ready.value, processingDelay: processingDelay)
        }

        static func makeDelegatedMotion() async throws -> Fixture {
            let media = try DemoTestMedia.makeRoot()
            do {
                let pairing = UUID().uuidString
                let still = media.appendingPathComponent("synthetic.jpg")
                let motion = media.appendingPathComponent("synthetic.mov")
                let compact = media.appendingPathComponent("compact.jpg")
                try Synthetic.photo(at: still, .init(width: 1600, height: 1200, quality: 1, contentIdentifier: pairing))
                try await Synthetic.video(at: motion, .init(width: 640, height: 480, frames: 45,
                    bitrate: 12_000_000, audioChannels: 1, liveIdentifier: pairing))
                try Synthetic.photo(at: compact, .init(width: 800, height: 600, quality: 0.5, contentIdentifier: pairing))
                try #require(try await LivePhotoMotionCompressor.contentIdentifier(of: motion) == pairing)
                try #require(await LivePhotoValidator.validate(photo: still, video: motion) == .valid,
                             "The delegated fixture must be a real, accepted synthetic Live Photo before staging")
                let sample = DemoSample(name: "synthetic-live", kind: "live_photo", date: "2024-05-01T12:34:56-07:00",
                    width: 1600, height: 1200, seconds: 1.5,
                    files: ["photo": still.lastPathComponent, "paired_video": motion.lastPathComponent],
                    compact: ["photo": compact.lastPathComponent, "paired_video": motion.lastPathComponent])
                try JSONEncoder().encode([sample]).write(to: media.appendingPathComponent("samples.json"))
                return Fixture(media: media, ownsMedia: true)
            } catch {
                try? FileManager.default.removeItem(at: media)
                throw error
            }
        }

        init(media: URL, processingDelay: (@Sendable (ServerAPI.AssetKind) -> TimeInterval)? = nil, ownsMedia: Bool = false) {
            self.media = media
            self.ownsMedia = ownsMedia
            let asked = asked
            session = DemoSession(folder: folder, defaults: UserDefaults(suiteName: settingsName)!, pace: 0,
                                  media: media, processingDelay: processingDelay) { asked.ask($0) }
            ledger = CompactLedger(url: folder.appendingPathComponent("ledger.json"))
            DemoServer.running.withLock { $0 = session.server }
            // Setup's pages reach it through the shared session, as while the demo is on.
            URLProtocol.registerClass(DemoURLProtocol.self)
        }

        deinit {
            URLProtocol.unregisterClass(DemoURLProtocol.self)
            DemoServer.running.withLock { $0 = nil }
            try? FileManager.default.removeItem(at: folder)
            if ownsMedia { try? FileManager.default.removeItem(at: media) }
            UserDefaults.standard.removePersistentDomain(forName: settingsName)
        }

        func pairedClient() async throws -> ServerClient {
            let pairing = try await ServerPairing.pair(link: .init(serverURL: DemoServer.baseURL, code: "DEMO-2468"),
                deviceName: "Test iPhone", installID: try DefaultsInstallation(defaults: session.defaults).load().id)
            return ServerClient(baseURL: DemoServer.baseURL, token: pairing.response.token, trust: .demo)
        }
    }

    private actor DiscoveryClock {
        private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
        private(set) var intervals: [Duration] = []
        var waiting: Int { pending.count }

        func sleep(_ duration: Duration) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else {
                        intervals.append(duration)
                        pending[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        func advance() -> Bool {
            guard let id = pending.keys.first, let continuation = pending.removeValue(forKey: id) else { return false }
            continuation.resume()
            return true
        }

        func advanceAll() {
            let continuations = Array(pending.values)
            pending = [:]
            for continuation in continuations { continuation.resume() }
        }

        private func cancel(_ id: UUID) { pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
    }

    private actor ControlledRemote: BackupRemote {
        nonisolated let baseURL: URL
        private let base: any BackupRemote
        private let beforeVerify: @Sendable (BackupAPI.Version) async -> Void
        private let delegatesMotion: Bool
        private let chunkLimit: Int64?
        private let waitForReadyOnCompletion: Bool
        private let appendBarrier: OneShotBarrier?
        private let appendFailure: URLError.Code?
        private var appendFailures: Int
        private var changesFailure: (any Error)?
        private var completedUploads = 0
        private(set) var requestAttempts = 0
        private(set) var downloadsBeforeUploadsFinished: [Int] = []
        private var released: Bool
        private(set) var held = 0
        private(set) var verified: [BackupAPI.Version] = []
        private(set) var admittedUploadIDs: [UUID] = []
        private(set) var appends: [(uploadID: UUID, offset: Int64, count: Int)] = []

        init(_ base: any BackupRemote, address: URL? = nil, delaysReady: Bool = false, delegatesMotion: Bool = false,
             chunkLimit: Int64? = nil, appendBarrier: OneShotBarrier? = nil,
             waitForReadyOnCompletion: Bool = false,
             appendFailure: URLError.Code? = nil,
             appendFailures: Int = 1,
             beforeVerify: @escaping @Sendable (BackupAPI.Version) async -> Void = { _ in }) {
            self.base = base
            baseURL = address ?? base.baseURL
            released = !delaysReady
            self.delegatesMotion = delegatesMotion
            self.chunkLimit = chunkLimit
            self.waitForReadyOnCompletion = waitForReadyOnCompletion
            self.appendBarrier = appendBarrier
            self.appendFailure = appendFailure
            self.appendFailures = appendFailures
            self.beforeVerify = beforeVerify
        }

        private func delivery(_ receipt: BackupAPI.Receipt) -> BackupAPI.Receipt {
            guard delegatesMotion, var derivative = receipt.derivative,
                  derivative.resources.contains(where: { $0.role == .pairedVideo }) else { return receipt }
            var receipt = receipt
            derivative.resources.removeAll { $0.role == .pairedVideo }
            derivative.deviceCompresses = [.pairedVideo]
            receipt.derivative = derivative
            return receipt
        }

        func release() { released = true }
        func failNextChanges(_ code: URLError.Code) { changesFailure = URLError(code) }
        func failNextChanges(_ failure: ServerClient.Failure) { changesFailure = failure }
        func changes(after cursor: Int64, epoch: String) async throws -> BackupAPI.Changes {
            requestAttempts += 1
            if let failure = changesFailure {
                changesFailure = nil
                throw failure
            }
            var page = try await base.changes(after: cursor, epoch: epoch)
            if !released, page.changes.contains(where: { $0.receipt.compact == .ready }) {
                held += 1
                return .init(origin: page.origin, cursor: cursor, hasMore: false, changes: [])
            }
            page.changes = page.changes.map { .init(sequence: $0.sequence, receipt: delivery($0.receipt)) }
            return page
        }
        func capabilities() async throws -> BackupAPI.Capabilities { try await base.capabilities() }
        func submit(_ request: BackupAPI.Request) async throws -> BackupAPI.Receipt {
            requestAttempts += 1
            return delivery(try await base.submit(request))
        }
        func lookup(operationID: UUID) async throws -> [BackupAPI.Receipt] {
            try await base.lookup(operationID: operationID).map { delivery($0) }
        }
        func status(_ requestID: UUID) async throws -> BackupAPI.Receipt { delivery(try await base.status(requestID)) }
        func command(requestID: UUID, _ command: BackupAPI.Command) async throws -> BackupAPI.Receipt {
            delivery(try await base.command(requestID: requestID, command))
        }
        func admitUpload(_ request: BackupAPI.UploadRequest) async throws -> BackupAPI.UploadAdmission {
            admittedUploadIDs.append(request.uploadID)
            return try await base.admitUpload(request)
        }
        func uploadPosition(_ uploadID: UUID) async throws -> BackupUploadPosition {
            var position = try await base.uploadPosition(uploadID)
            if let chunkLimit { position.maximumChunkBytes = min(position.maximumChunkBytes, chunkLimit) }
            return position
        }
        func append(_ bytes: Data, uploadID: UUID, offset: Int64) async throws -> Int64 {
            requestAttempts += 1
            await appendBarrier?.pause()
            try Task.checkCancellation()
            if let code = appendFailure, appendFailures > 0 {
                appendFailures -= 1
                throw URLError(code)
            }
            let next = try await base.append(bytes, uploadID: uploadID, offset: offset)
            appends.append((uploadID, offset, bytes.count))
            return next
        }
        func completeUpload(_ uploadID: UUID) async throws -> BackupAPI.Receipt {
            var receipt = try await base.completeUpload(uploadID)
            if waitForReadyOnCompletion {
                let deadline = Date().addingTimeInterval(20)
                while ![BackupAPI.CompactState.ready, .held, .failed].contains(receipt.compact), Date() < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                    receipt = try await base.status(receipt.requestID)
                }
            }
            completedUploads += 1
            return delivery(receipt)
        }
        func snapshot(continuation: String?) async throws -> BackupAPI.Snapshot {
            var page = try await base.snapshot(continuation: continuation)
            page.receipts = page.receipts.map { delivery($0) }
            return page
        }
        func download(generation: UUID, resource: ServerAPI.CompactResource, to file: URL) async throws -> HTTPURLResponse {
            downloadsBeforeUploadsFinished.append(completedUploads)
            return try await base.download(generation: generation, resource: resource, to: file)
        }
        func downloadOriginal(version: BackupAPI.Version, requestID: UUID,
                              resource: ServerAPI.ResourceDescriptor, to file: URL) async throws -> HTTPURLResponse {
            try await base.downloadOriginal(version: version, requestID: requestID, resource: resource, to: file)
        }
        func verify(_ version: BackupAPI.Version) async throws -> BackupAPI.OriginalProof {
            await beforeVerify(version)
            let proof = try await base.verify(version)
            verified.append(version)
            return proof
        }
        func acknowledge(_ acknowledgement: BackupAPI.DeliveryAcknowledgement) async throws { try await base.acknowledge(acknowledgement) }
    }

    private func eventually(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            await Task.yield()
        }
        try #require(try await condition(), "The synthetic delivery did not reach its expected state")
    }

    private actor OneShotBarrier {
        private let pauseAt: Int
        private(set) var arrivals = 0
        private var released = false
        private var waiter: CheckedContinuation<Void, Never>?

        init(pauseAt: Int = 1) { self.pauseAt = pauseAt }

        func pause() async {
            arrivals += 1
            guard arrivals == pauseAt, !released else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    private func automaticRunHoldingRefresh(
        premium: Premium,
        exercise: @MainActor (Fixture, AppSettings, CompactJob, AutomaticMode) async throws -> Void
    ) async throws -> (summary: AutomaticMode.Summary, operations: [BackupStore.Operation]) {
        let fixture = try await Fixture.make(), barrier = OneShotBarrier()
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let client = try await fixture.pairedClient()
        try settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let job = CompactJob(settings: settings, ledger: fixture.ledger)
        let automatic = AutomaticMode(url: fixture.folder.appendingPathComponent("automatic.json"),
            photos: fixture.session.library, system: false, refreshServerInfo: {
                await $0.refreshServerInfo()
                await barrier.pause()
            })
        let photo = try sample(fixture.session.library, "photo")
        try await job.ledger.store.setKeptDecision(
            fixture.session.library.allIdentifiers().filter { $0 != photo.id },
            namespace: job.ledger.namespace, kept: true)
        await automatic.enable(existing: true)
        let run = Task { await automatic.run(settings: settings, job: job, premium: premium, notify: false) }
        do {
            try await eventually { await barrier.arrivals > 0 }
            #expect(automatic.running && settings.serverStatus == .reachable)
            try await exercise(fixture, settings, job, automatic)
            #expect(await barrier.arrivals == 1)
            await barrier.release()
            let summary = await run.value
            #expect(!automatic.running)
            let operations = try await job.ledger.store.operations()
            await job.stopAndWait()
            try await job.ledger.store.close()
            return (summary, operations)
        } catch {
            await barrier.release()
            _ = await run.value
            await job.stopAndWait()
            try? await job.ledger.store.close()
            throw error
        }
    }

    @Test func automaticRunOwnsSelectionBeforeItsFirstSuspension() async throws {
        let premium = Premium(ownBuild: true, listens: false)
        let result = try await automaticRunHoldingRefresh(premium: premium) { _, settings, job, automatic in
            let overlap = await automatic.run(settings: settings, job: job, premium: premium, notify: false)
            #expect(overlap == AutomaticMode.Summary())
            #expect(automatic.running, "The overlapping call must not release the first run's ownership")
            let admitted = try await job.ledger.store.operations()
            #expect(admitted.isEmpty)
        }
        #expect(result.summary.queued == 1 && result.summary.skipped == nil)
        #expect(result.operations.count == 1, "The owning run must still be able to admit its selection")
    }

    enum AutomaticInvalidation: CaseIterable, Sendable { case disableReenable, repaired, premiumRevoked }

    @Test(arguments: AutomaticInvalidation.allCases)
    func automaticRunCannotAdmitObsoleteWorkAfterARefresh(_ change: AutomaticInvalidation) async throws {
        let owned = Mutex(true)
        let premium = Premium(ownBuild: false, owned: { owned.withLock { $0 } },
            testFlightWithoutProduct: { false }, listens: false)
        await premium.refresh()
        try #require(premium.isUnlocked)
        let result = try await automaticRunHoldingRefresh(premium: premium) { fixture, settings, job, automatic in
            switch change {
            case .disableReenable:
                automatic.disable()
                await automatic.enable(existing: true)
                #expect(automatic.enabled && premium.isUnlocked)
            case .repaired:
                let oldToken = settings.client?.token
                let client = try await fixture.pairedClient()
                try settings.finishPairing(serverURL: DemoServer.baseURL,
                    response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                    pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
                #expect(settings.client?.token != oldToken && settings.serverStatus == .reachable)
            case .premiumRevoked:
                owned.withLock { $0 = false }
                await premium.refresh()
                #expect(!premium.isUnlocked && automatic.enabled)
            }
            #expect(try await job.ledger.store.operations().isEmpty)
        }
        #expect(result.summary.queued == 0 && result.summary.skipped == nil)
        #expect(result.operations.isEmpty, "A stale producer must not create even a durable admission")
    }

    private func withAdmissionJob(fixture supplied: Fixture? = nil,
        remote: @MainActor (any BackupRemote) -> any BackupRemote = { $0 },
        job makeJob: @MainActor (AppSettings, CompactLedger) -> CompactJob = { CompactJob(settings: $0, ledger: $1) },
        _ exercise: @MainActor (Fixture, CompactJob, BackupBindingContext) async throws -> Void
    ) async throws {
        let fixture: Fixture
        if let supplied { fixture = supplied } else { fixture = try await Fixture.make() }
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let client = try await fixture.pairedClient()
        try settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let job = makeJob(settings, fixture.ledger)
        defer {
            job.coordinator.admitted = { _, _ in }
            job.coordinator.changed = { _ in }
            job.coordinator.localWork = { _ in }
            job.onPhaseChange = nil
        }
        do {
            var context = try await settings.backupContext(store: job.ledger.store, namespace: job.ledger.namespace)
            context.remote = remote(context.remote)
            let policy = try await settings.backupSpacePolicy(store: job.ledger.store)
            try await job.coordinator.activate(context, policy: policy)
            try await eventually { job.queueLoaded }
            try await exercise(fixture, job, context)
        } catch {
            await job.stopAndWait()
            try? await job.ledger.store.close()
            throw error
        }
        await job.stopAndWait()
        try await job.ledger.store.close()
    }

    @Test func freshAdmissionSeedsBeforeChangedAndTheFirstLocalWork() async throws {
        try await withAdmissionJob { fixture, job, context in
            let admitted = job.coordinator.admitted, changed = job.coordinator.changed, localWork = job.coordinator.localWork
            var events: [String] = []
            job.coordinator.admitted = { ids, bindingID in
                admitted(ids, bindingID)
                events.append("admitted")
                #expect(bindingID == context.binding.id && !ids.isEmpty && job.hasPendingWork)
                #expect(job.runProgress.total == 0)
                // No older driver exists: visibility starts only inside this fresh admission.
                job.setVisible(true)
            }
            job.coordinator.changed = { ids in
                if !ids.isEmpty { events.append("changed") }
                await changed(ids)
            }
            job.coordinator.localWork = { count in
                if count > 0, !events.contains("local") {
                    events.append("local")
                    #expect(job.hasPendingWork)
                }
                localWork(count)
            }
            let photo = try sample(fixture.session.library, "photo")
            _ = try await job.coordinator.admit([photo.id], compact: true, trigger: .manual)
            try await eventually { events.contains("local") }
            #expect(Array(events.prefix(3)) == ["admitted", "changed", "local"])
        }
    }

    @Test func manyMultiQuantumVideosBackUpWithoutQueueProblem() async throws {
        let media = try DemoTestMedia.makeRoot()
        var ownsMedia = false
        defer { if !ownsMedia { try? FileManager.default.removeItem(at: media) } }
        var samples: [DemoSample] = []
        var minimumSize = Int.max
        for index in 0..<6 {
            let original = media.appendingPathComponent("video-\(index).mov")
            let compact = media.appendingPathComponent("compact-\(index).mov")
            try await Synthetic.video(at: original, .init(width: 800 + index * 2, height: 600,
                frames: 60, bitrate: 8_000_000, audioChannels: 1))
            try await Synthetic.video(at: compact, .init(width: 160, height: 120,
                frames: 60, bitrate: 96_000, audioChannels: 1))
            minimumSize = min(minimumSize, try PhotoLibrary.size(of: original))
            samples.append(DemoSample(name: "video-\(index)", kind: "video", date: "2024-05-0\(index + 1)T12:00:00Z",
                width: 800 + index * 2, height: 600, seconds: 2,
                files: ["video": original.lastPathComponent], compact: ["video": compact.lastPathComponent]))
        }
        try JSONEncoder().encode(samples).write(to: media.appendingPathComponent("samples.json"))
        let fixture = Fixture(media: media, ownsMedia: true)
        ownsMedia = true
        let chunkLimit = Int64(max(1_024, min(65_536, minimumSize / 32)))
        var controlled: ControlledRemote?
        try await withAdmissionJob(fixture: fixture, remote: { remote in
            let wrapper = ControlledRemote(remote, chunkLimit: chunkLimit, waitForReadyOnCompletion: true)
            controlled = wrapper
            return wrapper
        }) { _, job, _ in
            let remote = try #require(controlled)
            let handler = job.coordinator.event
            var slotRefusals = 0
            job.coordinator.event = { event in
                if case .deferred(_, _, let error) = event, (error as? BackupSpaceFailure) == .transferLimit { slotRefusals += 1 }
                handler(event)
                #expect(job.status.problem == nil && job.status.isVisible)
            }
            let localWork = job.coordinator.localWork
            var observedLeaseGap = false
            job.coordinator.localWork = { count in
                localWork(count)
                if count == 0, job.status.counts.copiesSaved < 6 {
                    observedLeaseGap = true
                    #expect(job.status.isActive && job.status.problem == nil)
                }
            }
            job.setVisible(true)
            #expect(await job.enqueue(samples.map(\.id)) == Set(samples.map(\.id)))
            var safe = 0, saved = 0
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline, job.status.phase != .done {
                #expect(job.status.isActive && job.status.problem == nil && job.queueProblem == nil)
                #expect(job.status.counts.total == 6)
                #expect(job.status.counts.originalsSafe >= safe && job.status.counts.copiesSaved >= saved)
                safe = job.status.counts.originalsSafe; saved = job.status.counts.copiesSaved
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(job.status.phase == .done && job.status.counts.copiesSaved == 6)
            #expect(slotRefusals == 0 && observedLeaseGap)
            #expect(await remote.downloadsBeforeUploadsFinished.contains { $0 < 6 })
            #expect(try await job.ledger.store.transfers().allSatisfy { $0.state.terminal })
            try await eventually { !job.isRunning }
            let operation = try #require(try await job.ledger.store.currentOperations([samples[0].id], namespace: job.ledger.namespace).first)
            job.coordinator.progress(operation.id, "Uploading 100%")
            #expect(job.runProgress.current == nil && job.states[samples[0].id]?.phase == .saved)
            job.coordinator.event = handler
        }
    }

    @Test func admissionsKeepRunMembershipAcrossLeaseGapsAndResetAfterDone() async throws {
        try await withAdmissionJob { fixture, job, _ in
            let photos = Array(fixture.session.library.samples.filter { $0.kind == "photo" }.prefix(3))
            try #require(photos.count == 3)
            #expect(await job.enqueue([photos[0].id]) == [photos[0].id])
            try await eventually { job.status.counts.total == 1 }
            #expect(job.status.isActive && !job.isRunning)
            #expect(await job.enqueue([photos[1].id]) == [photos[1].id])
            try await eventually { job.status.counts.total == 2 }
            #expect(await job.enqueue([photos[1].id]) == [photos[1].id])
            #expect(job.status.counts.total == 2)
            try await job.runOpportunity()
            job.setVisible(true)
            try await eventually { job.status.phase == .done }
            #expect(job.status.counts.total == 2)
            job.setVisible(false)
            #expect(await job.enqueue([photos[2].id]) == [photos[2].id])
            try await eventually { job.status.counts.total == 1 }
            #expect(job.status.isActive && job.status.counts.originalsSafe == 0)
        }
    }

    @Test func oneContinuedOpportunitySurvivesRetryAndServerOnlyWork() async throws {
        var remote: ControlledRemote?
        let clock = DiscoveryClock(), statusClock = DiscoveryClock(), time = RetryTime()
        try await withAdmissionJob(remote: { base in
            let controlled = ControlledRemote(base, delaysReady: true, appendFailure: .timedOut)
            remote = controlled
            return controlled
        }, job: {
            CompactJob(settings: $0, ledger: $1, retrySleep: { try await clock.sleep($0) },
                retryNow: { time.now() }, statusNow: { time.now() }, statusSleep: { try await statusClock.sleep($0) })
        }) { fixture, job, _ in
            let controlled = try #require(remote), photo = try sample(fixture.session.library, "photo")
            job.setVisible(true)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            var ended = false
            let opportunity = Task {
                defer { ended = true }
                try await job.runOpportunity(continuous: true)
            }
            defer { opportunity.cancel() }
            try await eventually { await clock.waiting == 1 && job.waitingForServer && !job.isRunning }
            #expect(job.status.isActive && !ended && job.queueProblem == nil)
            time.advance(6)
            #expect(await clock.advance())
            try await eventually { job.retainedCount == 1 && !job.isRunning }
            time.advance(4)
            try await eventually {
                await statusClock.advanceAll()
                return job.status.phase == .waitingForServer
            }
            #expect(!job.isRunning && !ended && job.status.counts.originalsSafe == 1)
            await controlled.release()
            try await opportunity.value
            try await eventually { job.status.phase == .done }
            #expect(ended && job.status.counts.copiesSaved == 1 && job.queueProblem == nil)
        }
    }

    @Test func aHealthyContinuedBackgroundOpportunityStillDiscoversAndSavesResults() async throws {
        var remote: ControlledRemote?
        try await withAdmissionJob(remote: {
            let controlled = ControlledRemote($0, delaysReady: true)
            remote = controlled
            return controlled
        }) { fixture, job, _ in
            let photo = try sample(fixture.session.library, "photo"), controlled = try #require(remote)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            var ended = false
            let opportunity = Task {
                defer { ended = true }
                try await job.runOpportunity(continuous: true)
            }
            defer { opportunity.cancel() }
            try await eventually { await controlled.held > 0 && job.retainedCount == 1 }
            #expect(!ended && !job.coordinator.isForegroundActive)
            await controlled.release()
            try await opportunity.value
            try await eventually { job.status.phase == .done }
            #expect(job.status.counts.copiesSaved == 1 && job.queueProblem == nil)
        }
    }

    @Test func aContinuedBackgroundOpportunityYieldsInsteadOfRetryingAMissingServer() async throws {
        let clock = DiscoveryClock(), discoveryClock = DiscoveryClock()
        try await withAdmissionJob(remote: {
            ControlledRemote($0, appendFailure: .cannotConnectToHost)
        }, job: {
            CompactJob(settings: $0, ledger: $1, discoverySleep: { try await discoveryClock.sleep($0) },
                retrySleep: { try await clock.sleep($0) })
        }) { fixture, job, _ in
            let photo = try sample(fixture.session.library, "photo")
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await job.runOpportunity(continuous: true)
            let operation = try #require(try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first)
            #expect(operation.notBefore != nil && job.hasPendingWork && job.queueProblem == nil)
            #expect(await clock.intervals.isEmpty)
            try await eventually { await discoveryClock.waiting == 0 }
        }
    }

    @Test func aTerminalDiscoveryFailureEndsAContinuedOpportunityWithoutRestartingIt() async throws {
        let clock = DiscoveryClock()
        var remote: ControlledRemote?
        try await withAdmissionJob(remote: {
            let controlled = ControlledRemote($0, delaysReady: true)
            remote = controlled
            return controlled
        }, job: { CompactJob(settings: $0, ledger: $1, discoverySleep: { try await clock.sleep($0) }) }) { fixture, job, _ in
            let photo = try sample(fixture.session.library, "photo"), controlled = try #require(remote)
            job.setVisible(true)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            var ended = false
            let opportunity = Task {
                defer { ended = true }
                try await job.runOpportunity(continuous: true)
            }
            defer { opportunity.cancel() }
            try await eventually { await clock.waiting == 1 && job.retainedCount == 1 && !job.isRunning }
            let attempts = await controlled.requestAttempts
            await controlled.failNextChanges(ServerClient.Failure(status: 409, message: "History changed",
                code: BackupAPI.ErrorCode.historyChanged))
            #expect(await clock.advance())
            try await eventually { ended }
            try await opportunity.value
            #expect(job.status.problem?.action == .updateServer)
            #expect(await controlled.requestAttempts == attempts + 1)
            #expect(await clock.waiting == 0)
        }
    }

    @Test func retryingWorkingSpaceRefreshesThePolicyAndTheActualDeferral() async throws {
        try await withAdmissionJob { fixture, job, context in
            let defaults = job.settings.defaults
            defaults.set(1, forKey: "backupWorkspaceBytes")
            let small = try await job.settings.backupSpacePolicy(store: job.ledger.store)
            try await job.coordinator.activate(context, policy: small)
            job.setVisible(true)
            let photo = try sample(fixture.session.library, "photo")
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await eventually {
                let operation = try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first
                return operation?.notBefore != nil && !job.isRunning
            }
            #expect(job.queueProblem == nil && job.status.isActive)
            defaults.set(64 * 1_024 * 1_024, forKey: "backupWorkspaceBytes")
            job.retryQueueNow()
            try await eventually { job.states[photo.id]?.phase == .saved }
            #expect(job.queueProblem == nil)
        }
    }

    @Test func admissionMetadataFailureDoesNotPublishASeedOrScheduleProjection() async throws {
        try await withAdmissionJob { fixture, job, _ in
            let store = job.ledger.store
            try await store.mutateState { @Sendable connection in
                try connection.execute("""
                    CREATE TRIGGER fail_admission_metadata BEFORE INSERT ON meta
                    WHEN NEW.key LIKE 'admission:%'
                    BEGIN SELECT RAISE(ABORT, 'injected admission metadata failure'); END
                    """)
            }
            var admitted = false, changed = false
            let note = job.coordinator.admitted
            job.coordinator.admitted = { ids, bindingID in admitted = true; note(ids, bindingID) }
            job.coordinator.changed = { _ in changed = true }
            let photo = try sample(fixture.session.library, "photo")
            await #expect(throws: BackupDatabase.Failure.self) {
                _ = try await job.coordinator.admit([photo.id], compact: true, trigger: .manual)
            }
            #expect(!admitted && !changed && job.admissionSeeds.isEmpty && !job.hasPendingWork)
            #expect(try await store.currentOperations([photo.id], namespace: job.ledger.namespace).count == 1)
        }
    }

    @Test func reusedFinishedAdmissionDrainsItsSeedWithoutInventingPendingWork() async throws {
        try await withAdmissionJob { fixture, job, context in
            let photo = try sample(fixture.session.library, "photo"), store = job.ledger.store
            #expect(await job.enqueue([photo.id], backUpOnly: [photo.id]) == [photo.id])
            try await job.runOpportunity()
            try await job.runOpportunity()
            try await eventually { job.states[photo.id]?.isFinished == true && !job.hasPendingWork }
            let first = try #require(try await store.currentOperations([photo.id], namespace: job.ledger.namespace).first)
            try #require(first.bindingID == context.binding.id && first.desired == .active)
            try #require(first.backup == .retained && !first.wantsCompact && first.delivery != .importedVerified)
            let finished = CompactJob.project(first, kept: false)
            try #require(finished.isFinished)
            job.setVisible(true)
            #expect(!job.measuresBackupFrames)
            let note = job.coordinator.admitted
            var seeded = false, measuring = false
            job.coordinator.admitted = { ids, bindingID in
                note(ids, bindingID)
                seeded = job.hasPendingWork && job.admissionSeeds[first.id] != nil
                measuring = job.measuresBackupFrames
            }
            let reused = try await job.coordinator.admit([photo.id], compact: false, trigger: .automatic)
            #expect(reused.operationIDs == [first.id])
            #expect(seeded)
            #expect(measuring)
            try await eventually { job.admissionSeeds.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames }
            #expect(job.states[photo.id] == finished)
        }
    }

    @Test(arguments: [false, true])
    func restoredQueueCountsOnlyResumedWorkAsThisLaunchsBackup(open: Bool) async throws {
        try await withAdmissionJob { fixture, job, context in
            let photos = Array(fixture.session.library.samples.filter { $0.kind == "photo" }.prefix(2))
            try #require(photos.count == 2)
            let journey = JourneyLog(defaults: job.settings.defaults, tips: false)
            job.onRunFinished = { journey.backupFinished() }
            #expect(await job.enqueue([photos[0].id]) == [photos[0].id])
            try await job.runOpportunity()
            try await job.runOpportunity()
            try await eventually { job.states[photos[0].id]?.phase == .saved }
            let lastBackup = try #require(journey.lastBackup)
            if open {
                _ = try await job.ledger.store.admit([photos[1].id], namespace: job.ledger.namespace,
                    bindingID: context.binding.id, profile: .standard, compact: true)
            }
            await job.stopAndWait()
            let resumed = CompactJob(settings: job.settings, ledger: job.ledger)
            let controller = LibraryController(settings: job.settings, job: resumed,
                premium: Premium(ownBuild: false, listens: false),
                automatic: AutomaticMode(url: fixture.folder.appendingPathComponent("automatic.json"),
                    photos: fixture.session.library, system: false),
                copyFinder: CopyFinder(url: fixture.folder.appendingPathComponent("finder.json"),
                    photos: fixture.session.library))
            var finishes = 0
            let finished = resumed.onRunFinished
            resumed.onRunFinished = { finishes += 1; finished?() }
            do {
                await resumed.refreshQueue()
                try await eventually { resumed.queueLoaded }
                #expect(finishes == 0 && controller.journey.lastBackup == lastBackup)
                #expect(resumed.runProgress.total == (open ? 1 : 0) && resumed.runProgress.done == 0)
                #expect(resumed.states[photos[0].id]?.phase == .saved)
                #expect((controller.accessoryInputs.backingUp != nil) == open)
                if open {
                    try await resumed.runOpportunity()
                    try await resumed.runOpportunity()
                    try await eventually { resumed.states[photos[1].id]?.phase == .saved && finishes == 1 }
                    #expect(resumed.runProgress.total == 1 && resumed.runProgress.done == 1)
                }
                await controller.stopAndWait()
            } catch {
                await controller.stopAndWait()
                throw error
            }
        }
    }

    @Test func aFinishCallbackSuspendedBeforeItsTaskStartsDoesNotLeaveTheAccessoryRunning() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        model.job.onRunFinished?()
        await model.library.suspendAndWait()
        await Task.yield()
        #expect(model.library.accessoryInputs.backingUp == nil)
        await model.library.stopAndWait()
    }

    @Test(arguments: [false, true])
    func requestedCoverageDrainsNilAndNeverProjectedSupersededAdmissions(superseded: Bool) async throws {
        try await withAdmissionJob { fixture, job, context in
            var id = UUID()
            if superseded {
                let photo = try sample(fixture.session.library, "photo"), store = job.ledger.store
                let first = try await store.admit([photo.id], namespace: job.ledger.namespace,
                    bindingID: context.binding.id, profile: .standard, compact: true)
                id = try #require(first.operationIDs.first)
                try await store.rememberAdmission(first, trigger: .manual)
                job.coordinator.admitted([id], context.binding.id)
                try await store.setDesired(.cancelled, operationID: id)
                let replacement = try await store.admit([photo.id], namespace: job.ledger.namespace,
                    bindingID: context.binding.id, profile: .standard, compact: true)
                #expect(replacement.operationIDs != first.operationIDs)
                try await store.setKeptDecision([photo.id], namespace: job.ledger.namespace, kept: true)
            } else {
                job.coordinator.admitted([id], context.binding.id)
            }
            #expect(job.hasPendingWork && job.admissionSeeds[id] != nil)
            await job.coordinator.changed([id])
            try await eventually { job.admissionSeeds.isEmpty && !job.hasPendingWork }
            #expect(job.items.count == (superseded ? 1 : 0))
        }
    }

    @Test func projectionFailureDropsUnownedSeedsAndSurfacesTheQueueProblem() async throws {
        try await withAdmissionJob { _, job, context in
            let id = UUID()
            job.coordinator.admitted([id], context.binding.id)
            #expect(job.hasPendingWork)
            try await job.ledger.store.close()
            await job.coordinator.changed([id])
            try await eventually { job.queueProblem != nil && job.admissionSeeds.isEmpty && !job.hasPendingWork }
        }
    }

    @Test func admissionSeedsRespectSuspensionResumeReloadBindingResetAndRetirement() async throws {
        try await withAdmissionJob { _, job, context in
            let id = UUID()
            job.setVisible(true)
            job.coordinator.admitted([id], UUID())
            #expect(job.admissionSeeds.isEmpty)
            job.coordinator.admitted([id], context.binding.id)
            #expect(job.hasPendingWork && job.measuresBackupFrames)
            await job.suspendAndWait()
            let suspended = job.admissionSeeds
            #expect(suspended[id] != nil && job.hasPendingWork && !job.measuresBackupFrames)
            job.coordinator.admitted([UUID()], context.binding.id)
            #expect(job.admissionSeeds == suspended)
            job.resumeExecution()
            try await eventually { job.admissionSeeds.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames }
            job.coordinator.admitted([id], context.binding.id)
            job.invalidateBinding()
            #expect(job.admissionSeeds.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames)
            job.retire()
            job.coordinator.admitted([id], context.binding.id)
            #expect(job.admissionSeeds.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames)
        }
    }

    @Test(arguments: [false, true])
    func aSameIDReseedDuringAnOlderProjectionSurvivesItsCoveredTokenCleanup(reload: Bool) async throws {
        try await withAdmissionJob { fixture, job, context in
            let photo = try sample(fixture.session.library, "photo"), store = job.ledger.store
            let batch = try await store.admit([photo.id], namespace: job.ledger.namespace,
                bindingID: context.binding.id, profile: .standard, compact: true)
            let id = try #require(batch.operationIDs.first), late = UUID()
            var notices = 0
            job.onPhaseChange = { notices += 1 }
            await job.coordinator.changed([id])
            try await eventually { notices == 1 }
            try await store.setKeptDecision([photo.id], namespace: job.ledger.namespace, kept: true)
            job.coordinator.admitted([id], context.binding.id)
            let coveredToken = try #require(job.admissionSeeds[id])
            let bindingID = context.binding.id
            // This fires inside the real applyProjection, after its reads but before coverage cleanup.
            withObservationTracking {
                _ = job.states
            } onChange: {
                MainActor.assumeIsolated { job.coordinator.admitted([id, late], bindingID) }
            }
            await job.coordinator.changed(reload ? [] : [id])
            try await eventually { notices == 2 }
            #expect(job.states[photo.id]?.phase == .unchanged)
            #expect(job.admissionSeeds[id] != nil && job.admissionSeeds[id] != coveredToken)
            #expect(job.admissionSeeds[late] != nil && job.hasPendingWork)
            // The newer admission's requested pass owns both the new token and the nil fetch.
            await job.coordinator.changed([id, late])
            try await eventually { job.admissionSeeds.isEmpty && !job.hasPendingWork }
        }
    }

    @Test func fullReloadKeepsCoverageUntilItsLastPage() async throws {
        try await withAdmissionJob { _, job, context in
            let ids = (0..<201).map { "admission-coverage-\($0)" }, store = job.ledger.store
            let batch = try await store.admit(ids, namespace: job.ledger.namespace,
                bindingID: context.binding.id, profile: .standard, compact: true)
            try await store.setKeptDecision(ids, namespace: job.ledger.namespace, kept: true)
            let last = try #require(batch.operationIDs.last)
            var boundaryCovered = false
            let lastPageCovered = Mutex<Bool?>(nil)
            job.onPhaseChange = {
                if job.items.count == 200 {
                    boundaryCovered = job.admissionSeeds[last] != nil
                    withObservationTracking { _ = job.states } onChange: {
                        MainActor.assumeIsolated {
                            let covered = job.admissionSeeds[last] != nil
                            lastPageCovered.withLock { $0 = covered }
                        }
                    }
                }
            }
            job.coordinator.admitted([last], context.binding.id)
            await job.coordinator.changed([])
            try await eventually { job.items.count == 201 && job.admissionSeeds.isEmpty && !job.hasPendingWork }
            #expect(boundaryCovered && lastPageCovered.withLock { $0 } == true)
        }
    }

    @Test func foregroundDiscoveryDeliversAfterItsInitialBackoffAndPublishesTheFreeUpOffer() async throws {
        let fixture = try await Fixture.make(), clock = DiscoveryClock()
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let job = CompactJob(settings: settings, ledger: fixture.ledger,
                             discoverySleep: { try await clock.sleep($0) })
        let automatic = AutomaticMode(url: fixture.folder.appendingPathComponent("automatic.json"),
                                      photos: fixture.session.library, system: false)
        let finder = CopyFinder(url: fixture.folder.appendingPathComponent("finder.json"), photos: fixture.session.library)
        let controller = LibraryController(settings: settings, job: job,
            premium: Premium(ownBuild: false, listens: false), automatic: automatic, copyFinder: finder)
        do {
            let client = try await fixture.pairedClient()
            try settings.finishPairing(serverURL: DemoServer.baseURL,
                response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
            var context = try await settings.backupContext(store: job.ledger.store, namespace: job.ledger.namespace)
            let remote = ControlledRemote(context.remote, delaysReady: true)
            context.remote = remote
            let policy = try await settings.backupSpacePolicy(store: job.ledger.store)
            try await job.coordinator.activate(context, policy: policy)
            await controller.library.reload()
            job.setVisible(true)
            let photo = try sample(fixture.session.library, "photo")
            controller.backUp([photo.id])
            try await eventually {
                let operation = try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first
                return operation?.backup == .retained && !job.isRunning && job.hasPendingWork && job.hasRemoteWork
            }
            for attempt in 1...7 {
                try await eventually { await clock.waiting == 1 }
                #expect(await clock.advance())
                try await eventually { await remote.held == attempt }
                #expect(!job.isRunning && controller.ready.count == 0 && controller.finished == nil)
                #expect(job.hasPendingWork && job.hasRemoteWork && !controller.showsRemoteNotice)
                guard case .backingUp(let status, _, nil)? = AccessoryLadder.pick(controller.accessoryInputs) else {
                    Issue.record("Server waiting must keep the progress row without inventing a ready offer")
                    break
                }
                #expect(status.isActive && status.counts.serverQueued + status.counts.serverProcessing == 1)
                #expect(job.measuresBackupFrames)
            }
            #expect(await clock.intervals.prefix(7) == [.seconds(1), .seconds(2), .seconds(4), .seconds(8),
                                                        .seconds(15), .seconds(30), .seconds(30)])
            try await eventually { await clock.waiting == 1 }
            let sleeps = await clock.intervals.count
            job.setVisible(false)
            #expect(!job.measuresBackupFrames && job.hasPendingWork)
            job.setVisible(true)
            #expect(job.measuresBackupFrames)
            try await eventually {
                let count = await clock.intervals.count, waiting = await clock.waiting
                return count > sleeps && waiting == 1
            }
            for delay in [5, 15, 30, 60, 120, 120] {
                await remote.failNextChanges(.cannotConnectToHost)
                #expect(await clock.advance())
                try await eventually {
                    let waiting = await clock.waiting, last = await clock.intervals.last
                    return waiting == 1 && last == .seconds(delay)
                }
            }
            await remote.release()
            #expect(await clock.advance())
            try await eventually { controller.finished?.originals == [photo.id] && controller.ready.count == 1 }
            try await eventually {
                if case .finished? = AccessoryLadder.pick(controller.accessoryInputs) { return true }
                return false
            }
            let entry = try #require(try await job.ledger.entry(for: photo.id))
            #expect(entry.verifiedCompact && fixture.session.library.isCopy(entry.compactIdentifier))
            #expect(!job.isRunning && job.queueProblem == nil)
            #expect(!job.hasPendingWork && !job.measuresBackupFrames)
            job.setVisible(false)
            job.setVisible(true)
            #expect(!job.measuresBackupFrames)
        } catch let failure {
            await controller.stopAndWait()
            do { try await job.ledger.store.close() } catch { Issue.record(error) }
            throw failure
        }
        await controller.stopAndWait()
        try await job.ledger.store.close()
        #expect(await clock.waiting == 0)
    }

    private final class RetryTime: Sendable {
        private let date = Mutex(Date())
        func now() -> Date { date.withLock { $0 } }
        func advance(_ seconds: TimeInterval = 301) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    @Test(arguments: [BackupStatus.Wait.connection, .serverBusy])
    func deferredBadgesShareTheStatusGraceAndKeepExecutingItemsWorking(_ wait: BackupStatus.Wait) async throws {
        let time = RetryTime(), statusClock = DiscoveryClock(), retryClock = DiscoveryClock(), barrier = OneShotBarrier(pauseAt: 2)
        var controlled: ControlledRemote?
        try await withAdmissionJob(remote: {
            let remote = ControlledRemote($0, appendBarrier: barrier, appendFailure: .cannotConnectToHost)
            controlled = remote
            return remote
        }, job: {
            CompactJob(settings: $0, ledger: $1, retrySleep: { try await retryClock.sleep($0) },
                retryNow: { time.now() }, statusNow: { time.now() }, statusSleep: { try await statusClock.sleep($0) })
        }) { fixture, job, _ in
            do {
                job.setVisible(true)
                let photo = try sample(fixture.session.library, "photo")
                #expect(await job.enqueue([photo.id]) == [photo.id])
                try await eventually { await retryClock.waiting == 1 && !job.isRunning }
                if wait == .serverBusy { job.showQueueProblem(ServerClient.Failure(status: 503, message: "Busy")) }
                #expect(job.states[photo.id]?.phase == .working && job.backupWait == nil)
                time.advance(4)
                await job.coordinator.changed([])
                try await eventually { await statusClock.waiting > 0 }
                #expect(job.states[photo.id]?.phase == .working && job.backupWait == nil)
                time.advance(2)
                try await eventually {
                    await statusClock.advanceAll()
                    return job.backupWait == wait && job.states[photo.id]?.phase == .waiting
                }
                #expect(LibraryState.badge(job: job.states[photo.id], backedUp: false) == .waiting)
                #expect(BackupStatusWords.destination(wait: job.backupWait, server: "polonium")
                    == BackupStatusWords.title(job.status, server: "polonium"))
                #expect(BackupStatusWords.title(job.status, server: "polonium") == (wait == .connection ? "Waiting for polonium" : "polonium is busy"))
                time.advance(1)
                job.showQueueProblem(BackupSpaceFailure.workingSpaceRequired)
                #expect(job.backupWait == wait && job.states[photo.id]?.phase == .waiting)
                let id = try #require(try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first?.id)
                #expect(!job.coordinator.isWorking(id))
                time.advance()
                #expect(await retryClock.advance())
                try await eventually { await barrier.arrivals == 2 && job.coordinator.isWorking(id) }
                #expect(job.backupWait == wait && job.states[photo.id]?.phase == .working)
                #expect(LibraryState.badge(job: job.states[photo.id], backedUp: false) == .working)
                await barrier.release()
                try await eventually { job.states[photo.id]?.phase == .saved }
                time.advance(2)
                await statusClock.advanceAll()
                try await eventually { job.backupWait == nil }
                #expect(Set(await controlled?.admittedUploadIDs ?? []).count == 1)
            } catch {
                await barrier.release()
                throw error
            }
        }
    }

    @Test func theFirstRecoveredUploadWakesTheWholeDeferredSelection() async throws {
        let time = RetryTime(), retryClock = DiscoveryClock(), statusClock = DiscoveryClock()
        let discoveryClock = DiscoveryClock(), barrier = OneShotBarrier(pauseAt: 4)
        try await withAdmissionJob(remote: {
            ControlledRemote($0, appendBarrier: barrier, appendFailure: .cannotConnectToHost, appendFailures: 2)
        }, job: {
            CompactJob(settings: $0, ledger: $1, discoverySleep: { try await discoveryClock.sleep($0) },
                retrySleep: { try await retryClock.sleep($0) }, retryNow: { time.now() },
                statusNow: { time.now() }, statusSleep: { try await statusClock.sleep($0) })
        }) { fixture, job, _ in
            do {
                job.setVisible(true)
                let ids = try [sample(fixture.session.library, "photo").id, sample(fixture.session.library, "video").id]
                #expect(await job.enqueue(ids) == Set(ids))
                try await eventually {
                    let operations = try await job.ledger.store.currentOperations(ids, namespace: job.ledger.namespace)
                    return operations.count == 2 && operations.allSatisfy { $0.notBefore != nil && $0.lease == nil }
                }
                try await eventually { await retryClock.waiting == 1 }
                time.advance(6)
                try await eventually {
                    await statusClock.advanceAll()
                    return job.backupWait == .connection
                }
                #expect(await retryClock.advance())
                try await eventually {
                    let held = await barrier.arrivals == 4
                    return held && job.retainedCount == 1 && job.backupWait == nil
                }
                #expect(BackupStatusWords.destination(wait: job.backupWait, server: "polonium") == "Backing up to polonium")
                #expect(job.queueProblem == nil)
                await barrier.release()
            } catch {
                await barrier.release()
                throw error
            }
        }
    }

    @Test func aBriefConnectionBlipNeverChangesTheBadge() async throws {
        let time = RetryTime(), clock = DiscoveryClock()
        try await withAdmissionJob(job: {
            CompactJob(settings: $0, ledger: $1, statusNow: { time.now() }, statusSleep: { try await clock.sleep($0) })
        }) { fixture, job, context in
            let photo = try sample(fixture.session.library, "photo")
            let batch = try await job.ledger.store.admit([photo.id], namespace: job.ledger.namespace,
                bindingID: context.binding.id, profile: .standard, compact: true)
            let id = try #require(batch.operationIDs.first)
            let lease = try #require(try await job.ledger.store.claim(id, stage: .preparation))
            await job.coordinator.changed([id])
            try await eventually { job.states[photo.id]?.phase == .working }
            job.showQueueProblem(URLError(.cannotConnectToHost))
            time.advance(4)
            job.queueRecovered()
            await job.coordinator.changed([id])
            try await eventually { job.status.wait == nil }
            #expect(job.states[photo.id]?.phase == .working)
            #expect(BackupStatusWords.destination(wait: job.backupWait, server: "polonium") == "Backing up to polonium")
            try await job.ledger.store.deferLease(lease)
        }
    }

    private final class TestNetwork: NetworkAvailabilitySource, Sendable {
        private struct State {
            var path = NetworkPath(satisfied: true)
            var observers: [UUID: @Sendable (NetworkPath) -> Void] = [:]
        }
        private let state = Mutex(State())
        var path: NetworkPath { state.withLock { $0.path } }
        func observe(_ change: @escaping @Sendable (NetworkPath) -> Void) -> UUID {
            let id = UUID()
            state.withLock { $0.observers[id] = change }
            return id
        }
        func removeObserver(_ id: UUID) { state.withLock { $0.observers[id] = nil } }
        func send(_ path: NetworkPath) {
            let observers = state.withLock { $0.path = path; return Array($0.observers.values) }
            for observer in observers { observer(path) }
        }
    }

    private final class TestPresence: ServerPresenceSource {
        var observers: [UUID: @MainActor (ServerDiscovery.Found) -> Void] = [:]
        func observe(_ sighting: @escaping @MainActor (ServerDiscovery.Found) -> Void) -> UUID? {
            let id = UUID()
            observers[id] = sighting
            return id
        }
        func removeObserver(_ id: UUID) { observers[id] = nil }
        func send(_ found: ServerDiscovery.Found) { for observer in Array(observers.values) { observer(found) } }
    }

    @Test func availabilityRefreshesBeforeAQueueContextHasLoaded() async throws {
        let fixture = try await Fixture.make(), network = TestNetwork()
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let job = CompactJob(settings: settings, ledger: fixture.ledger, network: network)
        var refreshes = 0
        let handler = job.coordinator.event
        job.coordinator.event = {
            handler($0)
            if case .availabilityChanged = $0 { refreshes += 1 }
        }
        job.setVisible(true)
        #expect(refreshes == 1 && job.bindingContext == nil)
        network.send(.init(satisfied: true))
        try await eventually { refreshes > 1 }
        await job.stopAndWait()
        try await job.ledger.store.close()
    }

    @Test(arguments: [false, true])
    func unavailablePathsMakeNoRequestsAndPathEventsResumeImmediately(cellularOnly: Bool) async throws {
        let network = TestNetwork(), retryClock = DiscoveryClock()
        var controlled: ControlledRemote?
        try await withAdmissionJob(remote: {
            let remote = ControlledRemote($0, address: URL(string: "https://192.168.10.2:8890"),
                appendFailure: .cannotConnectToHost)
            controlled = remote
            return remote
        }, job: { CompactJob(settings: $0, ledger: $1, retrySleep: { try await retryClock.sleep($0) }, network: network) }) { fixture, job, context in
            let remote = try #require(controlled)
            network.send(.init(satisfied: cellularOnly, cellularOnly: cellularOnly))
            try await eventually { !job.isRunning }
            let before = await remote.requestAttempts
            job.setVisible(true)
            let photo = try sample(fixture.session.library, "photo")
            #expect(await job.enqueue([photo.id]) == [photo.id])
            await job.coordinator.changed([])
            try await eventually { job.states[photo.id] != nil }
            #expect(await remote.requestAttempts == before)
            network.send(.init(satisfied: true))
            try await eventually { await retryClock.waiting == 1 }
            let deferred = try #require(try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first)
            #expect(deferred.notBefore != nil)
            let attempts = await remote.requestAttempts
            #expect(await retryClock.intervals.count == 1)
            // A second satisfied update models joining Wi-Fi or changing gateway/VPN without an offline interval.
            network.send(.init(satisfied: true))
            try await eventually { job.states[photo.id]?.phase == .saved }
            #expect(await remote.requestAttempts > attempts)
            #expect(await retryClock.waiting == 0)
            #expect(job.bindingContext?.binding.id == context.binding.id)
        }
    }

    @Test(arguments: [false, true])
    func pairedBonjourOrForegroundWakesADeferredUploadButUnknownServicesDoNot(foreground: Bool) async throws {
        let network = TestNetwork(), presence = TestPresence(), clock = DiscoveryClock(), discoveryClock = DiscoveryClock()
        var controlled: ControlledRemote?
        try await withAdmissionJob(remote: {
            let remote = ControlledRemote($0, appendFailure: .cannotConnectToHost)
            controlled = remote
            return remote
        }, job: {
            CompactJob(settings: $0, ledger: $1, discoverySleep: { try await discoveryClock.sleep($0) },
                retrySleep: { try await clock.sleep($0) }, network: network, presence: presence)
        }) { fixture, job, _ in
            job.setVisible(true)
            let photo = try sample(fixture.session.library, "photo"), remote = try #require(controlled)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await eventually { await clock.waiting == 1 }
            let attempts = await remote.requestAttempts
            let name = try #require(job.settings.bonjourServiceName)
            let untrusted = try #require(ServerKeyFingerprint(bytes: Data(repeating: 9, count: 32)))
            presence.send(.init(name: name, url: URL(string: "https://unknown.local:8890"), fingerprintHint: untrusted))
            presence.send(.init(name: "Unknown", url: DemoServer.baseURL, fingerprintHint: DemoServer.fingerprint))
            presence.send(.init(name: name, url: DemoServer.baseURL))
            #expect(await remote.requestAttempts == attempts)
            #expect(await clock.waiting == 1)
            #expect(job.settings.serverURL == DemoServer.baseURL)
            if foreground {
                job.setVisible(false)
                try await eventually { await clock.waiting == 0 }
                job.setVisible(true)
            } else {
                presence.send(.init(name: name, url: URL(string: "https://new-address.local:8890"), fingerprintHint: DemoServer.fingerprint))
            }
            try await eventually {
                let waiting = await clock.waiting
                return job.retainedCount == 1 && waiting == 0
            }
            try await eventually {
                await discoveryClock.advanceAll()
                return job.states[photo.id]?.phase == .saved
            }
            #expect(await clock.waiting == 0)
            #expect(Set(await remote.admittedUploadIDs).count == 1)
            #expect(job.settings.serverURL == DemoServer.baseURL)
            job.setVisible(false)
            #expect(presence.observers.isEmpty)
        }
    }

    @Test(arguments: [
        NetworkPath(satisfied: true, interfaces: [.wifi]),
        .init(satisfied: true, interfaces: [.cellular, .other]),
        .init(satisfied: true, interfaces: [.wired]),
        .init(satisfied: true, interfaces: [])
    ]) func possiblyReachableLocalPathsDoAttemptRequests(_ path: NetworkPath) async throws {
        let network = TestNetwork()
        var controlled: ControlledRemote?
        try await withAdmissionJob(remote: {
            let remote = ControlledRemote($0, address: URL(string: "https://192.168.10.2:8890"))
            controlled = remote
            return remote
        }, job: { CompactJob(settings: $0, ledger: $1, network: network) }) { fixture, job, _ in
            network.send(path)
            let photo = try sample(fixture.session.library, "photo")
            let attempts = await controlled?.requestAttempts ?? 0
            job.setVisible(true)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await eventually { job.states[photo.id]?.phase == .saved }
            #expect((await controlled?.requestAttempts ?? 0) > attempts)
        }
    }

    @Test func aPublicHTTPSNameBacksUpOverCellular() async throws {
        let network = TestNetwork()
        try await withAdmissionJob(remote: {
            ControlledRemote($0, address: URL(string: "https://photos.example.com"))
        }, job: { CompactJob(settings: $0, ledger: $1, network: network) }) { fixture, job, _ in
            network.send(.init(satisfied: true, interfaces: [.cellular]))
            let photo = try sample(fixture.session.library, "photo")
            job.setVisible(true)
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await eventually { job.states[photo.id]?.phase == .saved }
        }
    }

    @Test(arguments: [URLError.Code.networkConnectionLost, .notConnectedToInternet, .timedOut,
                      .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed])
    func transientUploadFailuresWaitAndResumeWithoutAnotherTrigger(_ code: URLError.Code) async throws {
        let fixture = try await Fixture.make(), clock = DiscoveryClock(), time = RetryTime()
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let job = CompactJob(settings: settings, ledger: fixture.ledger,
            retrySleep: { try await clock.sleep($0) }, retryNow: { time.now() })
        do {
            let client = try await fixture.pairedClient()
            try settings.finishPairing(serverURL: DemoServer.baseURL,
                response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
            var context = try await settings.backupContext(store: job.ledger.store, namespace: job.ledger.namespace)
            context.remote = ControlledRemote(context.remote, appendFailure: code)
            let policy = try await settings.backupSpacePolicy(store: job.ledger.store)
            try await job.coordinator.activate(context, policy: policy)
            try await eventually { job.queueLoaded }
            job.setVisible(true)
            let photo = try sample(fixture.session.library, "photo")
            #expect(await job.enqueue([photo.id]) == [photo.id])
            try await eventually {
                let waiting = await clock.waiting
                return job.waitingForServer && job.status.isActive && waiting == 1
            }
            #expect(job.queueProblem == nil && job.hasPendingWork)
            let operation = try #require(try await job.ledger.store.currentOperations([photo.id], namespace: job.ledger.namespace).first)
            #expect(!operation.attention && operation.notBefore != nil && operation.lease == nil)
            #expect(await clock.intervals == [.seconds(5)])
            if code == .networkConnectionLost {
                await job.suspendAndWait()
                #expect(await clock.waiting == 0)
                job.resumeExecution()
                try await eventually { await clock.waiting == 1 }
                #expect(try await job.ledger.store.operation(operation.id)?.notBefore == operation.notBefore)
            }
            time.advance()
            #expect(await clock.advance())
            try await eventually { job.states[photo.id]?.phase == .saved && !job.waitingForServer }
            #expect(job.queueProblem == nil)
            await job.stopAndWait()
            try await job.ledger.store.close()
        } catch {
            await job.stopAndWait()
            try? await job.ledger.store.close()
            throw error
        }
        #expect(await clock.waiting == 0)
    }

    @Test func queueReconciliationClearsProblemsOnSuccessAndTryAgainButKeepsRealFailuresRed() async throws {
        try await withAdmissionJob { _, job, context in
            var controlled = context
            let remote = ControlledRemote(context.remote)
            controlled.remote = remote
            // The context has the same binding; use a fresh coordinator to install this remote.
            let other = CompactJob(settings: job.settings, ledger: job.ledger)
            do {
                let policy = try await job.settings.backupSpacePolicy(store: job.ledger.store)
                try await other.coordinator.activate(controlled, policy: policy)
                await remote.failNextChanges(.networkConnectionLost)
                await other.refreshQueue()
                #expect(other.waitingForServer && other.queueProblem == nil)
                await other.refreshQueue()
                #expect(!other.waitingForServer && other.queueProblem == nil)
                other.showQueueProblem(BackupStageFailure.blocked("A persistent processing failure"))
                #expect(other.queueProblem == "A persistent processing failure")
                await remote.failNextChanges(.notConnectedToInternet)
                await other.refreshQueue()
                #expect(other.queueProblem == nil && other.waitingForServer, "Try Again clears the old red banner immediately")
                await other.refreshQueue()
                #expect(other.queueProblem == nil && !other.waitingForServer)
                other.showQueueProblem(ServerClient.Failure(status: 500, message: "Persistent failure"))
                #expect(other.queueProblem == "Persistent failure" && !other.waitingForServer)
                await other.stopAndWait()
            } catch {
                await other.stopAndWait()
                throw error
            }
        }
    }

    @Test(arguments: [false, true])
    func workAdmittedWhileTheDriverChecksItsRetryDeadlineGetsAnotherDrive(foreground: Bool) async throws {
        try await withAdmissionJob { fixture, job, context in
            let clock = DiscoveryClock(), idle = OneShotBarrier()
            let coordinator = BackupCoordinator(store: job.ledger.store, photos: fixture.session.library,
                namespace: job.ledger.namespace, discoverySleep: { try await clock.sleep($0) })
            var opportunity: Task<Void, Error>?
            do {
                let policy = try await job.settings.backupSpacePolicy(store: job.ledger.store)
                try await coordinator.activate(context, policy: policy)
                coordinator.driverIdleGate = { await idle.pause() }
                if foreground { coordinator.setVisible(true) }
                else { opportunity = Task { try await coordinator.runOpportunity() } }
                try await eventually { await idle.arrivals == 1 }
                let photo = try sample(fixture.session.library, "photo")
                let batch = try await coordinator.admit([photo.id], compact: true, trigger: .manual)
                let id = try #require(batch.operationIDs.first)
                if foreground { try await eventually { await clock.waiting == 1 } }
                #expect(try await job.ledger.store.operation(id)?.backup == .selected)
                coordinator.driverIdleGate = nil
                await idle.release()
                // Discovery remains held: only the pending drive can start the admitted upload.
                if let opportunity {
                    try await opportunity.value
                    #expect(try await job.ledger.store.operation(id)?.backup == .retained)
                } else {
                    try await eventually { try await job.ledger.store.operation(id)?.backup == .retained }
                }
                try await coordinator.stopAndWait()
            } catch {
                opportunity?.cancel()
                await idle.release()
                try? await coordinator.stopAndWait()
                _ = try? await opportunity?.value
                throw error
            }
            #expect(await clock.waiting == 0)
        }
    }

    @Test func retainedGridFactNotifiesWithoutAPhaseChangeAndClearsAcrossBindingLifetime() async throws {
        let fixture = try await Fixture.make()
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let client = try await fixture.pairedClient()
        try settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let job = CompactJob(settings: settings, ledger: fixture.ledger)
        do {
            let store = job.ledger.store
            let context = try await settings.backupContext(store: store, namespace: job.ledger.namespace)
            let policy = try await settings.backupSpacePolicy(store: store)
            try await job.coordinator.activate(context, policy: policy)
            let photo = try sample(fixture.session.library, "photo")
            let batch = try await store.admit([photo.id], namespace: job.ledger.namespace,
                bindingID: context.binding.id, profile: .standard, compact: true)
            let id = try #require(batch.operationIDs.first)
            let lease = try #require(try await store.claim(id, stage: .preparation))
            let bytes = Data("synthetic original".utf8)
            let original = ServerAPI.ResourceDescriptor(role: .photo, filename: "original.heic",
                size: bytes.count, sha256: Fingerprint.sha256(of: bytes))
            let resource = BackupStore.Resource(fileID: UUID(), operationID: id, kind: .original, descriptor: original)
            _ = try store.files.prepareStaging(operationID: id)
            try bytes.write(to: store.files.stagedFile(operationID: id, fileID: resource.fileID))
            let manifest = BackupAPI.Manifest(kind: .photo, resources: [original])
            try await store.prepared(lease, manifest: manifest, resources: [resource])
            var notices = 0
            job.onPhaseChange = { notices += 1 }
            await job.coordinator.changed([id])
            try await eventually { job.states[photo.id]?.phase == .working && notices > 0 }
            #expect(job.compactInProgress.isEmpty)
            #expect(job.hasPendingWork && !job.measuresBackupFrames)
            _ = job.takePhaseChanges()
            let phaseVersion = job.phaseVersion, beforeNotices = notices

            let recipe = BackupAPI.Recipe(profile: .standard, backend: "test", pipelineVersion: 1)
            let version = BackupAPI.Version(origin: context.binding.origin, assetID: try manifest.assetID(),
                manifestID: try manifest.identifier(), descriptorGeneration: 1, recipeID: try recipe.identifier())
            let compact = Data("c".utf8)
            let receipt = BackupAPI.Receipt(requestID: UUID(), operationID: id, version: version, revision: 1,
                backup: .retained, compact: .ready, retention: .permanent, originals: [
                    .init(role: .photo, sha256: original.sha256, size: original.size, state: .verified,
                          receivedBytes: original.size, verifiedAt: Date()),
                ], derivative: .init(generationID: UUID(), version: version, resources: [
                    .init(role: .photo, filename: "compact.heic", size: compact.count, sha256: Fingerprint.sha256(of: compact)),
                ]))
            _ = try await store.apply(receipt, operationID: id, epoch: lease.epoch)
            await job.coordinator.changed([id])
            try await eventually { job.compactInProgress == [photo.id] && notices > beforeNotices }
            #expect(job.states[photo.id]?.phase == .working && job.phaseVersion > phaseVersion)
            let change = try #require(job.takePhaseChanges()[photo.id])
            #expect(change?.phase == .working)
            #expect(!job.isRunning && job.runProgress.done == 0)

            // Hold scheduling, not the presentation: exercise durable transitions without running
            // this deliberately synthetic descriptor through the real media pipeline.
            try await job.coordinator.pause()
            try await eventually { !job.hasPendingWork }
            job.setVisible(true)
            #expect(!job.measuresBackupFrames)
            try await store.setDesired(.active, operationID: id)
            await job.coordinator.changed([id])
            try await eventually { job.hasPendingWork && job.measuresBackupFrames }
            try await job.coordinator.pause()
            try await eventually { !job.hasPendingWork && !job.measuresBackupFrames }
            try await store.setDesired(.active, operationID: id)
            await job.coordinator.changed([id])
            try await eventually { job.hasPendingWork && job.measuresBackupFrames }
            let finalization = try #require(try await store.claim(id, stage: .finalization))
            await job.coordinator.changed([id])
            #expect(job.measuresBackupFrames && !job.isRunning)
            try await store.fail(finalization, code: "test.attention", message: "Synthetic attention")
            await job.coordinator.changed([id])
            try await eventually { !job.hasPendingWork && !job.measuresBackupFrames }
            try await store.retry(id)
            await job.coordinator.changed([id])
            try await eventually { job.hasPendingWork && job.measuresBackupFrames }
            try await store.setDesired(.cancelled, operationID: id)
            await job.coordinator.changed([id])
            try await eventually { !job.hasPendingWork && !job.measuresBackupFrames }
            try await store.setDesired(.active, operationID: id)
            await job.coordinator.changed([id])
            try await eventually { job.hasPendingWork && job.measuresBackupFrames }
            await job.suspendAndWait()
            #expect(job.hasPendingWork && !job.measuresBackupFrames)
            job.resumeExecution()
            try await eventually { job.measuresBackupFrames }
            job.setVisible(false)
            #expect(job.hasPendingWork && !job.measuresBackupFrames)
            job.setVisible(true)
            #expect(job.measuresBackupFrames)
            job.invalidateBinding()
            #expect(job.compactInProgress.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames)
            #expect(job.takePhaseChanges().keys.contains(photo.id))
            try await eventually { job.compactInProgress == [photo.id] }
            #expect(job.hasPendingWork && job.measuresBackupFrames)
            let reattached = try #require(job.bindingContext)
            #expect(reattached.binding.id != context.binding.id)
            #expect(try await store.operation(id)?.bindingID == reattached.binding.id)

            try await store.setDesired(.cancelled, operationID: id)
            let replacement = try await store.admit([photo.id], namespace: job.ledger.namespace,
                bindingID: reattached.binding.id, profile: .standard, compact: true)
            let replacementID = try #require(replacement.operationIDs.first)
            #expect(replacementID != id)
            let replacementLease = try #require(try await store.claim(replacementID, stage: .preparation))
            let replacementResource = BackupStore.Resource(fileID: UUID(), operationID: replacementID,
                kind: .original, descriptor: original)
            try await store.prepared(replacementLease, manifest: manifest, resources: [replacementResource])
            _ = job.takePhaseChanges()
            let beforeSupersession = job.phaseVersion
            await job.coordinator.changed([id])
            try await eventually {
                job.compactInProgress.isEmpty && job.states[photo.id]?.phase == .working && job.phaseVersion > beforeSupersession
            }
            #expect(job.takePhaseChanges().keys.contains(photo.id))
            var replacementReceipt = receipt
            replacementReceipt.operationID = replacementID
            replacementReceipt.requestID = UUID()
            _ = try await store.apply(replacementReceipt, operationID: replacementID, epoch: replacementLease.epoch)
            await job.coordinator.changed([replacementID])
            try await eventually { job.compactInProgress == [photo.id] }
            job.retire()
            #expect(job.compactInProgress.isEmpty && !job.hasPendingWork && !job.measuresBackupFrames)
            #expect(job.takePhaseChanges().keys.contains(photo.id))
            job.setVisible(false)
            job.setVisible(true)
            #expect(!job.measuresBackupFrames)
        } catch let failure {
            await job.stopAndWait()
            do { try await job.ledger.store.close() } catch { Issue.record(error) }
            throw failure
        }
        await job.stopAndWait()
        try await job.ledger.store.close()
    }

    @Test func catalogCopiesWaitForTheirReceiptInsteadOfInsertingTemporaryRows() async throws {
        let fixture = try await Fixture.make()
        let catalog = fixture.session.library
        let original = try sample(catalog, "photo")
        let item = try #require(catalog.demoItem(original.id))
        let library = LibraryModel(catalog: catalog)
        defer { library.stopObserving() }
        await library.reload()
        let before = GridData(state: library.state, filter: .all, media: nil, months: catalog.contents().months)

        let copy = try await catalog.addCompactCopy(of: original.id, files: item.files, move: false)
        #expect(catalog.contents().ids.contains(copy), "The import exists for verification and recovery")
        await library.reload()
        #expect(library.state.cells.map(\.id) == before.ids, "An import without a receipt must not insert a temporary row")
        #expect(library.state.cell(original.id)?.canFree == false)

        let receipt = CompactLedger.Entry(compactIdentifier: copy, originalBytes: 100, compactBytes: 10,
                                         savedAt: Date(), serverAssetID: "demo-original")
        await library.update(ledger: [original.id: receipt], job: [:])
        let after = GridData(state: library.state, filter: .all, media: nil, months: catalog.contents().months)
        #expect(library.state.cell(copy)?.original == original.id)
        #expect(library.state.cell(original.id) == nil)
        #expect(library.state.cells.count == before.cells.count)
        let position = try #require(before.positions[original.id])
        #expect(GridChange.replacements(from: before, to: after) == [position])
    }

    @Test func catalogObservationCancelsAndDoesNotRetainTheCatalog() async throws {
        let fixture = try await Fixture.make()
        var catalog: DemoLibrary? = DemoLibrary(folder: fixture.folder.appendingPathComponent("observed"),
                                                media: fixture.media, ask: { _ in true })
        weak var weakCatalog = catalog
        var model: LibraryModel? = LibraryModel(catalog: catalog!)
        weak var weakModel = model
        await model?.reload()
        model = nil
        catalog = nil
        #expect(weakModel == nil && weakCatalog == nil)

        let messages = ObservationCount()
        let observation = fixture.session.library.observe { messages.add() }
        let photo = try sample(fixture.session.library, "photo")
        _ = fixture.session.library.restore(photo.id)
        observation.cancel()
        observation.cancel()
        _ = fixture.session.library.restore(photo.id)
        #expect(messages.count == 1)
    }

    private final class ObservationCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test func freeUpThumbnailsHaveItemIdentityAndKeepTheirActivationOverride() async throws {
        let fixture = try await Fixture.make()
        let library = LibraryModel(catalog: fixture.session.library)
        await library.reload()
        let samples = Array(fixture.session.library.samples.prefix(2))
        let pairs = samples.map { FreeUpPair(original: "original-\($0.id)", compact: $0.id) }
        let items = FreeUpThumbnails.items(pairs, selected: pairs[1])
        let spoken = FreeUpThumbnails.accessibility(library: library, count: pairs.count)
        #expect(spoken(items[0], 0).label.contains(samples[0].itemKind.name))
        #expect(spoken(items[0], 0).value == "Compact copy, item 1 of 2")
        #expect(spoken(items[1], 1).value == "Compact copy, item 2 of 2")
        let collection = ThumbnailCollection()
        let view = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        collection.attach(to: view, library: library, side: 72, scale: 1)
        var activated: Int?
        collection.update(items: items, accessibility: (FreeUpThumbnails.label, FreeUpThumbnails.identifier),
                          itemAccessibility: spoken) { activated = $0 }
        let cell = ThumbnailCell(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        collection.configure(cell, at: 1)
        let element = try #require(cell.contentView.subviews.first { $0.isAccessibilityElement })
        #expect(element.accessibilityLabel == spoken(items[1], 1).label)
        #expect(element.accessibilityHint?.contains("Compare with the original") == true)
        #expect(element.accessibilityTraits.contains(.selected))
        #expect(element.accessibilityActivate() && activated == 1)
    }

    private actor HeldCompactor: Compacting {
        let marker: URL
        private var entered = false
        private var release: CheckedContinuation<Void, Never>?
        private var startWaiter: CheckedContinuation<Void, Never>?

        init(marker: URL) { self.marker = marker }

        func compact(_ localIdentifier: String, compactNow: Bool,
                     progress: @escaping @Sendable (String) -> Void) async throws -> CompactOutcome {
            entered = true
            startWaiter?.resume()
            startWaiter = nil
            await withCheckedContinuation { release = $0 }
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("finished".utf8).write(to: marker)
            return .unchanged("Synthetic completion")
        }

        func waitForStart() async {
            if entered { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func finish() { release?.resume(); release = nil }
    }

    @Test func retirementJoinsTheAdmittedWriterAndRejectsNewWork() async throws {
        let fixture = try await Fixture.make()
        let marker = fixture.folder.appendingPathComponent("writer-finished")
        let held = HeldCompactor(marker: marker)
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
                                   tokens: fixture.session.tokens, isDemo: true)
        let job = CompactJob(settings: settings, ledger: fixture.ledger, compactor: held)
        let ids = fixture.session.library.samples.prefix(2).map(\.id)
        await job.enqueue([ids[0]])
        await held.waitForStart()
        job.retire()
        var joined = false
        let retirement = Task {
            await job.stopAndWait()
            joined = true
        }
        await Task.yield()
        #expect(!joined && !FileManager.default.fileExists(atPath: marker.path))
        await job.enqueue([ids[1]])
        #expect(job.items.count == 1)
        await held.finish()
        await retirement.value
        #expect(joined && !job.isRunning && FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func retiredDemoCannotWriteOrRouteAnOldClientIntoANewSession() async throws {
        let fixture = try await Fixture.make()
        let oldClient = try await fixture.pairedClient()
        fixture.session.library.retire()
        await fixture.session.server.stopAndWait()
        let photo = try sample(fixture.session.library, "photo")
        #expect(fixture.session.library.restore(photo.id) == nil)
        await #expect(throws: CancellationError.self) { try await fixture.session.library.delete([photo.id]) }
        #expect(fixture.asked.all.isEmpty)
        #expect(throws: CancellationError.self) { try fixture.session.tokens.setToken("late", for: "old") }

        let next = DemoServer(folder: fixture.folder.appendingPathComponent("next-server"), pace: 0, bundledCompact: { _ in nil })
        DemoServer.running.withLock { $0 = next }
        await #expect(throws: ServerClient.Failure.self) { try await oldClient.health() }
        let current = ServerClient(baseURL: DemoServer.baseURL, trust: .demo)
        #expect(try await current.health().tls == true)
        #expect(await next.snapshot.assets.isEmpty)
    }

    @Test func keepAsIsResolvesCurrentAttentionAndSurvivesReopeningUntilManualRetry() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: true, listens: false))
        await model.history.load()
        await model.library.library.reload()
        let id = try sample(fixture.session.library, "photo").id
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        await model.job.refreshQueue()
        let context = try #require(model.job.bindingContext)
        let batch = try await model.job.ledger.store.admit([id], namespace: model.job.ledger.namespace,
            bindingID: context.binding.id, profile: .standard, compact: true)
        let operation = try #require(batch.operationIDs.first)
        let lease = try #require(try await model.job.ledger.store.claim(operation, stage: .preparation))
        try await model.job.ledger.store.fail(lease, code: "test_failure", message: "Synthetic attention")
        await model.job.refreshQueue()
        await model.library.refreshGrid()
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.job.states[id]?.phase != .failed || ActivityTab.attention(model).count != 1),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.job.isRunning)
        #expect(model.job.states[id]?.phase == .failed && ActivityTab.attention(model).count == 1)
        #expect(await model.library.keepAsIs(id))
        #expect(model.library.library.state.cell(id)?.badge == .kept)
        #expect(ActivityTab.attention(model).isEmpty)

        let reopened = AutomaticMode(url: fixture.folder.appendingPathComponent("automatic.json"),
                                    photos: fixture.session.library, system: false)
        reopened.useCanonicalDecisions(try await model.job.ledger.decisions())
        #expect(reopened.keptAsIs == [id])
        await reopened.enable(existing: true)
        #expect(reopened.keptAsIs == [id], "Turning Automatic Mode on must not discard an explicit user decision")
        try await reopened.retryKept([id], ledger: model.job.ledger)
        #expect(reopened.keptAsIs.isEmpty && !reopened.state.settled.contains(id))
        let blocked = fixture.folder.appendingPathComponent("not-a-directory")
        try Data().write(to: blocked)
        let unwritable = AutomaticMode(url: blocked.appendingPathComponent("automatic.json"),
                                       photos: fixture.session.library, system: false)
        let blockedLedger = CompactLedger(url: blocked.appendingPathComponent("ledger.json"))
        await #expect(throws: Error.self) { try await unwritable.keepAsIs(id, ledger: blockedLedger) }
        #expect(unwritable.keptAsIs.isEmpty)
        await model.library.stopAndWait()
    }

    @Test func firstReviewUsesTheExactApprovedCountRatherThanAnObsoleteTenItemPromise() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: true, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
                                        response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                                        pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photos = Array(fixture.session.library.samples.filter { $0.kind == "photo" }.prefix(12))
        try #require(photos.count == 12)
        #expect(await model.job.enqueue(photos.prefix(11).map(\.id)).count == 11)
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        await model.library.refreshReady()
        #expect(!model.settings.trialConfirmed && model.library.nextRemovalCount == 11)
        let approved = Set(model.library.ready.originals)
        #expect(await model.job.enqueue([photos[11].id]) == [photos[11].id])
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        await model.library.refreshReady()
        // The review's explicit They Look Right approval, scoped to what it displayed.
        model.settings.trialConfirmed = true
        await model.library.freeUp(only: approved)
        #expect(fixture.session.library.existing(Array(approved), includeHidden: true).isEmpty)
        #expect(fixture.session.library.demoItem(photos[11].id) != nil)
        await model.library.stopAndWait()
    }

    private func sample(_ library: DemoLibrary, _ kind: String) throws -> DemoSample {
        try #require(library.samples.first { $0.kind == kind })
    }

    private func backupDiagnostics(_ store: BackupStore, id: UUID) async throws -> String {
        guard let operation = try await store.operation(id) else { return "Missing backup operation \(id)" }
        let transfers = try await store.transfers(operationID: id).map {
            "\($0.kind) \($0.id): state=\($0.state), session=\($0.sessionID), upload=\(String(describing: $0.uploadID))"
        }
        let reservations = try await store.reservations(operationID: id)
        return """
        Operation \(id): desired=\(operation.desired), backup=\(operation.backup), compact=\(operation.compact), \
        delivery=\(operation.delivery), attention=\(operation.attention), problem=\(String(describing: operation.problem)), \
        lease=\(String(describing: operation.lease)), notBefore=\(String(describing: operation.notBefore))
        Transfers: \(transfers)
        Reservations: \(reservations)
        """
    }

    @Test func versionedLookupUsesTheServersNotFoundAndSingleReceiptWireContract() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photo = try sample(fixture.session.library, "photo")
        #expect(await model.job.enqueue([photo.id]) == [photo.id])
        let operations = try await model.job.ledger.store.currentOperations([photo.id], namespace: model.job.ledger.namespace)
        let operation = try #require(operations.first)
        let missingID = UUID()
        let missingRequest = try client.request("backup-requests", apiVersion: 2,
            query: [.init(name: "operation_id", value: missingID.uuidString)])
        let remote = ServerClientV2(client)
        let (_, missing) = try await client.data(for: missingRequest)
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)
        #expect(try await remote.lookup(operationID: missingID).isEmpty)

        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        let request = try client.request("backup-requests", apiVersion: 2,
            query: [.init(name: "operation_id", value: operation.id.uuidString)])
        let (data, found) = try await client.data(for: request)
        #expect((found as? HTTPURLResponse)?.statusCode == 200)
        let receipt = try ServerAPI.decoder.decode(BackupAPI.Receipt.self, from: data)
        #expect(receipt.operationID == operation.id)
        #expect(try await remote.lookup(operationID: operation.id) == [receipt])

        let unpaired = ServerClientV2(ServerClient(baseURL: DemoServer.baseURL, trust: .demo))
        do {
            _ = try await unpaired.lookup(operationID: operation.id)
            Issue.record("An authorization failure must not look like a missing request")
        } catch let failure as ServerClient.Failure {
            #expect(failure.status == 401)
        }
        await model.library.stopAndWait()
        try await model.closeDemoStore()
    }

    @Test func slowServerVideoDoesNotBlockALaterPhotoOrOwnLocalExecution() async throws {
        let fixture = try await Fixture.make(processingDelay: { $0 == .video ? 3_600 : 0 })
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let video = try sample(fixture.session.library, "video"), photo = try sample(fixture.session.library, "photo")
        let currentOffer = { model.library.freeUpOffer }
        #expect(currentOffer() == nil)
        #expect(await model.job.enqueue([video.id, photo.id]) == [video.id, photo.id])
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        let operations = try await model.job.ledger.store.currentOperations([video.id, photo.id], namespace: model.job.ledger.namespace)
        let held = try #require(operations.first { $0.itemID == video.id })
        let finished = try #require(operations.first { $0.itemID == photo.id })
        #expect(held.backup == .retained && held.compact == .processing)
        #expect(finished.delivery == .importedVerified)
        #expect(!model.job.isRunning && !model.premium.isUnlocked)
        try await eventually { model.job.hasPendingWork && model.library.ready.count == 1 }
        #expect(!model.job.measuresBackupFrames, "A background opportunity must not own a foreground frame window")
        #expect(!model.library.showsRemoteNotice)
        guard case .backingUp(let status, _, let offer)? = AccessoryLadder.pick(model.library.accessoryInputs) else {
            Issue.record("The ready photo must be offered while the video is still processing")
            await model.library.stopAndWait()
            try await model.closeDemoStore()
            return
        }
        #expect(status.isActive && status.counts.serverQueued + status.counts.serverProcessing == 1)
        #expect(offer?.count == 1)
        let firstOffer = try #require(currentOffer())
        #expect(firstOffer.originals == [photo.id])

        let later = try #require(fixture.session.library.samples.first { $0.kind == "photo" && $0.id != photo.id })
        model.library.backUp([later.id])
        // The controller records this only after adding the accepted items to its offer batch.
        try await eventually { !model.library.journey.manualBackupDays.isEmpty }
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        try await eventually { model.library.finished?.originals == [later.id] && model.library.ready.count == 2 }
        #expect(model.job.hasPendingWork && !model.job.isRunning)
        #expect(currentOffer()?.originals == [later.id], "The current finished offer takes priority over unrelated ready items")
        model.library.dismissFinished()
        let expanded = try #require(currentOffer())
        #expect(expanded.count == 2 && expanded.originals == [photo.id, later.id])
        #expect(firstOffer.originals == [photo.id], "A retained old row value is not the action's current scope")
        model.library.retire()
        #expect(currentOffer() == nil, "An old action cannot open a retired library's former offer")
        await model.library.stopAndWait()
        try await model.closeDemoStore()
    }

    private func withDelegatedMotion(
        _ exercise: @MainActor (Fixture, AppSettings, BackupBindingContext, ControlledRemote, BackupCoordinator, UUID, DemoSample) async throws -> Void
    ) async throws {
        let fixture = try await Fixture.makeDelegatedMotion()
        let library = fixture.session.library, ledger = fixture.ledger
        let settings = AppSettings(defaults: fixture.session.defaults, photos: library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let client = try await fixture.pairedClient()
        try settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        var context = try await settings.backupContext(store: ledger.store, namespace: ledger.namespace)
        // The real synthetic server keeps the complete original. Only its delivery is
        // presented as Linux's photo-only derivative plus delegated pairedVideo.
        let remote = ControlledRemote(context.remote, delaysReady: true, delegatesMotion: true)
        context.remote = remote
        let coordinator = BackupCoordinator(store: ledger.store, photos: library, namespace: ledger.namespace)
        do {
            let live = try sample(library, "live_photo")
            let policy = try await settings.backupSpacePolicy(store: ledger.store)
            try await coordinator.activate(context, policy: policy)
            let batch = try await coordinator.admit([live.id], compact: true, trigger: .manual)
            let id = try #require(batch.operationIDs.first)
            for _ in 0..<5 {
                try await coordinator.runOpportunity()
                if try await ledger.store.operation(id)?.backup == .retained, await remote.held > 0 { break }
            }
            let diagnostics = try await backupDiagnostics(ledger.store, id: id)
            #expect(try await ledger.store.operation(id)?.backup == .retained, "\(diagnostics)")
            try #require(await remote.held > 0)
            try await exercise(fixture, settings, context, remote, coordinator, id, live)
            try await coordinator.stopAndWait()
            try await ledger.store.close()
        } catch {
            try? await coordinator.stopAndWait()
            try? await ledger.store.close()
            throw error
        }
    }

    private func delegatedMotionPolicy(coordinator: BackupCoordinator, store: BackupStore, id: UUID,
                                       receipt: BackupAPI.Receipt, motionCopies: Int) async throws
        -> (policy: BackupSpacePolicy, transient: Int64, requiredBytes: Int64, details: String) {
        let workspace = try #require(coordinator.currentWorkspace)
        // The last upload's spool can be released only after its transfer completes, after apply()'s cleanup.
        // Measure the stable retained workspace, not bytes the next result reconciliation will reclaim.
        try await workspace.collectReleasedFiles()
        let resources = try await store.resources(id), transfers = try await store.transfers(operationID: id)
        let reservations = try await store.reservations(operationID: id)
        try #require(resources.allSatisfy { $0.kind != .motion }, "Expected fresh motion; resources=\(resources)")
        try #require(transfers.allSatisfy { $0.kind == .upload && $0.state == .completed },
                     "Expected only finished uploads before budgeting; transfers=\(transfers)")
        try #require(reservations.isEmpty, "Unexpected reservations before budgeting: \(reservations)")
        let transient = try store.files.spaceObservation().transientBytes
        let photo = try #require(receipt.derivative?.resources.first { $0.role == .photo })
        let motion = try #require(resources.first {
            $0.kind == .original && $0.descriptor.role == .pairedVideo && $0.availability == .present
        })
        let required = Int64(2 * photo.size + 4 * motion.descriptor.size)
        let policy = BackupSpacePolicy(
            maximumTransientBytes: transient + Int64(2 * photo.size + motionCopies * motion.descriptor.size),
            minimumAvailableBytes: 0, finalizationReserveBytes: 0, maximumTransfers: 3)
        return (policy, transient, required,
                "transient=\(transient), photoBytes=\(photo.size), motionBytes=\(motion.descriptor.size), requiredBytes=\(required), policy=\(policy)")
    }

    private func expectNoMotionPartials(_ store: BackupStore) throws {
        let files = try #require(FileManager.default.enumerator(at: store.files.staging, includingPropertiesForKeys: nil))
        for case let file as URL in files { #expect(!file.lastPathComponent.hasPrefix(".partial-")) }
        #expect(try PhotoResourceHandoff.orphans(in: store.files.staging, includingActive: true).isEmpty,
                "Motion reads must also finish or recover their identity-checked typed aliases")
    }

    @Test func freshDelegatedLinuxMotionIsCompressedOnTheIPhoneAndSavedAsAVerifiedPair() async throws {
        try await withDelegatedMotion { fixture, _, context, remote, coordinator, id, live in
            let library = fixture.session.library, ledger = fixture.ledger, store = ledger.store
            let generation = try library.sourceGeneration(live.id)
            let original = try await library.resourceFingerprints(live.id)
            let questions = fixture.asked.all.count
            let held = try #require(try await store.operation(id)?.receipt)
            let ready = try await remote.status(held.requestID)
            let budget = try await delegatedMotionPolicy(coordinator: coordinator, store: store, id: id, receipt: ready, motionCopies: 4)
            try await coordinator.activate(context, policy: budget.policy)
            let before = try store.files.spaceObservation()
            let space = "\(budget.details); beforeFinalization=\(before); activePolicy=\(String(describing: coordinator.currentWorkspace?.policy))"
            try #require(coordinator.currentWorkspace?.policy == budget.policy, "\(space)")
            try #require(before.transientBytes == budget.transient, "The measured workspace changed: \(space)")
            try #require(before.transientBytes + budget.requiredBytes == budget.policy.maximumTransientBytes,
                         "The positive case must allow exactly the 4x reservation: \(space)")
            var messages: [String] = []
            coordinator.progress = { _, message in messages.append(message) }
            await remote.release()
            for _ in 0..<5 {
                try await coordinator.runOpportunity()
                if try await store.operation(id)?.delivery == .importedVerified { break }
            }
            let operation = try #require(try await store.operation(id))
            let diagnostics = try await backupDiagnostics(store, id: id)
            #expect(operation.delivery == .importedVerified && !operation.attention && operation.problem == nil && operation.lease == nil,
                    "\(diagnostics); progress=\(messages); \(space)")
            let receipt = try #require(operation.receipt), derivative = try #require(receipt.derivative)
            #expect(derivative.deviceCompresses == [.pairedVideo] && derivative.resources.map(\.role) == [.photo])
            let compressing = try #require(messages.firstIndex(of: "Compressing motion"), "\(diagnostics); progress=\(messages)")
            let checking = try #require(messages.firstIndex(of: "Checking Live Photo"), "\(diagnostics); progress=\(messages)")
            #expect(compressing < checking)
            let resources = try await store.resources(id)
            let motions = resources.filter { $0.kind == .motion && $0.descriptor.role == .pairedVideo }
            try #require(motions.count == 1)
            let made = try #require(motions.first).descriptor
            let source = try #require(original.first { $0.role == .pairedVideo })
            // Simulator bitrate is not deterministic: either byte-identical fallback or a smaller encode is valid.
            #expect(made.sha256 == source.sha256 && made.size == source.size || made.size < source.size)
            let intent = try #require(try await store.importIntent(id))
            #expect(intent.phase == .verified && Set(intent.expected.map(\.role)) == [.photo, .pairedVideo])
            #expect(intent.expected.first { $0.role == .pairedVideo } == made)
            let photo = try #require(derivative.resources.first)
            #expect(intent.expected.first { $0.role == .photo } == .init(
                role: .photo, filename: photo.filename, size: photo.size, sha256: photo.sha256))
            let mapping = try #require(try await store.mappings(namespace: ledger.namespace)[live.id])
            let mapped = try #require(mapping.compactResources)
            // Saved fingerprints carry Photos' observed names and SHA-1, not the import plan's display fields.
            #expect(BackupValidation.matches(mapped, intent.expected), "mapped=\(mapped); expected=\(intent.expected)")
            #expect(mapping.proof?.retention == .permanent, "Expected permanent retention; proof=\(String(describing: mapping.proof))")
            let copy = try #require(library.demoItem(mapping.entry.compactIdentifier))
            #expect(copy.kind == .livePhoto && copy.motion != nil)
            let fingerprints = try await library.resourceFingerprints(copy.localIdentifier)
            #expect(mapped == fingerprints, "mapped=\(mapped); saved fingerprints=\(fingerprints)")
            #expect(fingerprints.first { $0.role == .pairedVideo }?.sha256 == made.sha256)
            #expect(library.existing([live.id], includeHidden: true) == [live.id])
            #expect(try library.sourceGeneration(live.id) == generation)
            #expect(try await library.resourceFingerprints(live.id) == original && fixture.asked.all.count == questions)
            try expectNoMotionPartials(store)
            let manifest = try #require(operation.manifest), proof = try #require(mapping.proof)
            #expect(BackupValidation.retained(proof, manifest: manifest, context: context, policy: .permanent))
            let remover = DurableOriginalRemover(context: context, ledger: ledger, photos: library)
            #expect(try await remover.candidates(only: [live.id]).count == 1)
            #expect(await !remote.verified.isEmpty)
        }
    }

    @Test func delegatedMotionReservesFourTimesTheMotionBeforeDownloadingOrEncoding() async throws {
        try await withDelegatedMotion { fixture, _, context, remote, coordinator, id, live in
            let library = fixture.session.library, ledger = fixture.ledger, store = ledger.store
            let identifiers = library.allIdentifiers(), album = library.albumMembers()
            let generation = try library.sourceGeneration(live.id), questions = fixture.asked.all.count
            let original = try await library.resourceFingerprints(live.id)
            let held = try #require(try await store.operation(id)?.receipt)
            let ready = try await remote.status(held.requestID)
            let budget = try await delegatedMotionPolicy(coordinator: coordinator, store: store, id: id, receipt: ready, motionCopies: 3)
            try await coordinator.activate(context, policy: budget.policy)
            let before = try store.files.spaceObservation()
            let space = "\(budget.details); beforeFinalization=\(before); activePolicy=\(String(describing: coordinator.currentWorkspace?.policy))"
            try #require(coordinator.currentWorkspace?.policy == budget.policy, "\(space)")
            try #require(before.transientBytes == budget.transient, "The measured workspace changed: \(space)")
            try #require(before.transientBytes + budget.requiredBytes > budget.policy.maximumTransientBytes,
                         "The negative case must not have room for the 4x reservation: \(space)")
            await remote.release()
            try await coordinator.runOpportunity()
            try await coordinator.runOpportunity()
            let operation = try #require(try await store.operation(id))
            let diagnostics = "\(try await backupDiagnostics(store, id: id)); \(space)"
            #expect(operation.notBefore != nil && !operation.attention && operation.problem == nil, "\(diagnostics)")
            #expect(operation.delivery != .importedVerified, "\(diagnostics)")
            let intent = try await store.importIntent(id)
            #expect(intent == nil, "Expected no import intent; actual=\(String(describing: intent)); \(diagnostics)")
            let resources = try await store.resources(id)
            #expect(resources.allSatisfy { $0.kind != .motion }, "Expected no made motion; resources=\(resources); \(diagnostics)")
            let transfers = try await store.transfers(operationID: id)
            #expect(transfers.allSatisfy { $0.kind != .download }, "Expected no downloads; transfers=\(transfers); \(diagnostics)")
            let reservations = try await store.reservations(operationID: id)
            #expect(reservations.isEmpty, "Expected no reservations; actual=\(reservations); \(diagnostics)")
            let motion = try #require(resources.first { $0.kind == .original && $0.descriptor.role == .pairedVideo })
            let digest = try Fingerprint.digests(of: store.files.stagedFile(operationID: id, fileID: motion.fileID))
            #expect(digest.sha256 == motion.descriptor.sha256 && digest.size == motion.descriptor.size,
                    "actual=\(digest); expected=\(motion.descriptor); \(diagnostics)")
            let currentIdentifiers = library.allIdentifiers(), currentAlbum = library.albumMembers()
            #expect(currentIdentifiers == identifiers && currentAlbum == album,
                    "identifiers: actual=\(currentIdentifiers), expected=\(identifiers); album: actual=\(currentAlbum), expected=\(album); \(diagnostics)")
            let currentGeneration = try library.sourceGeneration(live.id)
            #expect(currentGeneration == generation, "actual=\(currentGeneration); expected=\(generation); \(diagnostics)")
            let fingerprints = try await library.resourceFingerprints(live.id), asked = fixture.asked.all.count
            #expect(fingerprints == original && asked == questions,
                    "fingerprints: actual=\(fingerprints), expected=\(original); questions: actual=\(asked), expected=\(questions); \(diagnostics)")
            let remover = DurableOriginalRemover(context: context, ledger: ledger, photos: library)
            let candidates = try await remover.candidates(only: [live.id])
            #expect(candidates.isEmpty, "Expected no removal candidates; actual count=\(candidates.count); \(diagnostics)")
        }
    }

    @Test func cancelledDelegatedMotionLeavesNoPartialOrImportAndResumesToOnePair() async throws {
        try await withDelegatedMotion { fixture, settings, context, remote, coordinator, id, _ in
            let library = fixture.session.library, ledger = fixture.ledger, store = ledger.store
            let album = library.albumMembers()
            await remote.release()
            // Invisible reconciliation applies the receipt without starting finalization.
            try await coordinator.reconcile()
            let lease = try #require(try await store.claim(id, stage: .finalization))
            let operation = try #require(try await store.operation(id))
            let policy = try await settings.backupSpacePolicy(store: store)
            let finalizer = BackupFinalizer(store: store, photos: library, workspace: .init(store: store, policy: policy))
            let handle = Mutex<Task<BackupStore.SavedMapping, Error>?>(nil)
            let cancellation = Mutex<Task<Void, Never>?>(nil)
            let task = Task {
                try await finalizer.run(operation, lease: lease, context: context) { message in
                    if message == "Compressing motion" {
                        cancellation.withLock { task in
                            task = Task {
                                try? await Task.sleep(for: .milliseconds(150))
                                handle.withLock { $0 }?.cancel()
                            }
                        }
                    }
                }
            }
            handle.withLock { $0 = task }
            var cancelled = false
            do {
                _ = try await task.value
                try await store.release(lease)
            } catch is CancellationError {
                cancelled = true
                try await store.deferLease(lease)
            } catch {
                await cancellation.withLock { $0 }?.value
                print("Delegated finalization failed: \(error); \(try await backupDiagnostics(store, id: id))")
                throw error
            }
            await cancellation.withLock { $0 }?.value
            try expectNoMotionPartials(store)
            let resources = try await store.resources(id)
            let recorded = Set(resources.map { $0.fileID.uuidString })
            let directory = store.files.staging.appendingPathComponent(id.uuidString)
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    #expect(recorded.contains(file.lastPathComponent), "No unrecorded encode output may survive cancellation")
                }
            }
            if cancelled {
                let intent = try await store.importIntent(id)
                #expect(intent == nil || intent?.phase == .planned)
                let mappings = try await store.mappings(namespace: ledger.namespace)
                #expect(library.albumMembers() == album && mappings.isEmpty)
            }
            let cached = resources.first { $0.kind == .motion }
            if let cached {
                let digest = try Fingerprint.digests(of: store.files.stagedFile(operationID: id, fileID: cached.fileID))
                #expect(digest.sha256 == cached.descriptor.sha256 && digest.size == cached.descriptor.size)
            }
            var ghosts: [URL] = []
            if cached == nil {
                let ghost = UUID()
                try await store.saveMetadata("delegated-motion-output:" + id.uuidString, value: ghost)
                ghosts = LivePhotoMotionCompressor.workingFiles(for: store.files.stagedFile(operationID: id, fileID: ghost))
                for file in ghosts { try Data(repeating: 0xA5, count: 4_096).write(to: file) }
            }
            // If cancellation landed after recording, keep that verified motion to exercise cached reuse instead.
            for _ in 0..<5 {
                try await coordinator.runOpportunity()
                if try await store.operation(id)?.delivery == .importedVerified { break }
            }
            let diagnostics = try await backupDiagnostics(store, id: id)
            #expect(try await store.operation(id)?.delivery == .importedVerified, "\(diagnostics)")
            #expect(library.albumMembers().count == 1)
            let intent = try #require(try await store.importIntent(id))
            #expect(intent.phase == .verified)
            if let cached { #expect(intent.expected.first { $0.role == .pairedVideo } == cached.descriptor) }
            #expect(ghosts.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            try expectNoMotionPartials(store)
        }
    }

    @Test func uploadAfterAProcessRestartResumesFromTheServersOffsetWithTheSameUploadID() async throws {
        let fixture = try await Fixture.make(), library = fixture.session.library
        let settings = AppSettings(defaults: fixture.session.defaults, photos: library,
            tokens: fixture.session.tokens, session: fixture.session.server.clientSession, isDemo: true)
        let client = try await fixture.pairedClient()
        try settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let directory = fixture.folder.appendingPathComponent("Backup")
        let storeA = BackupStore(directory: directory, legacyURL: nil, processID: UUID())
        let ledgerA = CompactLedger(store: storeA)
        let coordinatorA = BackupCoordinator(store: storeA, photos: library, namespace: ledgerA.namespace)
        let barrier = OneShotBarrier(pauseAt: 3)
        var contextA = try await settings.backupContext(store: storeA, namespace: ledgerA.namespace)
        let base = contextA.remote
        let remoteA = ControlledRemote(base, chunkLimit: 65_536, appendBarrier: barrier)
        contextA.remote = remoteA
        let video = try sample(library, "video")
        let id: UUID
        let uploadID: UUID
        let serverOffset: Int64
        let size: Int64
        let policyA = try await settings.backupSpacePolicy(store: storeA)
        try await coordinatorA.activate(contextA, policy: policyA)
        let batch = try await coordinatorA.admit([video.id], compact: true, trigger: .manual)
        id = try #require(batch.operationIDs.first)
        let run = Task { try await coordinatorA.runOpportunity() }
        do {
            try await eventually { await barrier.arrivals == 3 }
            coordinatorA.suspend()
            await barrier.release()
            // Suspension cancels execution, not persisted desired intent.
            do { try await run.value } catch is CancellationError {}
            try await coordinatorA.stopAndWait()
            let operation = try #require(try await storeA.operation(id))
            size = Int64(try #require(operation.manifest?.resources.first { $0.role == .video }).size)
            uploadID = try #require(await remoteA.admittedUploadIDs.first)
            serverOffset = try await base.uploadPosition(uploadID).offset
            try #require(serverOffset > 0 && serverOffset < size)
            try #require(size - serverOffset > 4 * 65_536, "Resume must cross an upload quantum, not just finish its first four chunks")
            try await storeA.close()
        } catch {
            coordinatorA.suspend()
            await barrier.release()
            _ = try? await run.value
            try? await coordinatorA.stopAndWait()
            try? await storeA.close()
            throw error
        }
        let storeB = BackupStore(directory: directory, legacyURL: nil, processID: UUID())
        let ledgerB = CompactLedger(store: storeB)
        let coordinatorB = BackupCoordinator(store: storeB, photos: library, namespace: ledgerB.namespace)
        do {
            var contextB = try await settings.backupContext(store: storeB, namespace: ledgerB.namespace)
            #expect(contextB.session.id != contextA.session.id)
            let remoteB = ControlledRemote(contextB.remote, chunkLimit: 65_536)
            contextB.remote = remoteB
            let policyB = try await settings.backupSpacePolicy(store: storeB)
            try await coordinatorB.activate(contextB, policy: policyB)
            // No second admission or selection: reopening alone restores the original operation.
            for _ in 0..<5 {
                try await coordinatorB.runOpportunity()
                if try await storeB.operation(id)?.delivery == .importedVerified { break }
            }
            let operation = try #require(try await storeB.currentOperations([video.id], namespace: ledgerB.namespace).first)
            let diagnostics = try await backupDiagnostics(storeB, id: id)
            #expect(operation.id == id && operation.delivery == .importedVerified, "\(diagnostics)")
            let admittedA = await remoteA.admittedUploadIDs, admittedB = await remoteB.admittedUploadIDs
            let admitted = admittedA + admittedB
            #expect(!admitted.isEmpty && Set(admitted) == [uploadID])
            let appends = await remoteB.appends
            #expect(appends.first?.offset == serverOffset && appends.allSatisfy { $0.offset > 0 && $0.uploadID == uploadID })
            #expect(appends.reduce(Int64(0)) { $0 + Int64($1.count) } == size - serverOffset,
                    "serverOffset=\(serverOffset), size=\(size), appends=\(appends); \(diagnostics)")
            let transfers = try await storeB.transfers(operationID: id).filter { $0.kind == .upload }
            let old = transfers.filter { $0.sessionID == contextA.session.id }
            #expect(!old.isEmpty && old.allSatisfy { $0.state == .failed })
            #expect(transfers.contains { $0.sessionID == contextB.session.id && $0.state == .completed }, "\(diagnostics)")
            #expect(try await storeB.reservations().isEmpty, "\(diagnostics)")
            #expect(library.albumMembers().count == 1, "\(diagnostics)")
            try await coordinatorB.stopAndWait()
            try await storeB.close()
        } catch {
            try? await coordinatorB.stopAndWait()
            try? await storeB.close()
            throw error
        }
    }

    @Test func queuedManualWorkSurvivesJoinedRetirementWithoutPremiumOrBlindReimport() async throws {
        let fixture = try await Fixture.make()
        let first = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try first.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photo = try sample(fixture.session.library, "photo")
        #expect(await first.job.enqueue([photo.id]) == [photo.id])
        first.settings.defaults.set(true, forKey: "backupAdmissionsDisabled")
        let other = try #require(fixture.session.library.samples.first { $0.kind == "photo" && $0.id != photo.id })
        #expect(await first.job.enqueue([other.id]).isEmpty)
        #expect(try await first.job.ledger.store.currentOperations([other.id], namespace: first.job.ledger.namespace).isEmpty)
        try await first.job.runOpportunity()
        let before = try #require(try await first.job.ledger.store.currentOperations([photo.id], namespace: first.job.ledger.namespace).first)
        await first.library.stopAndWait()
        try await first.closeDemoStore()
        await #expect(throws: BackupStore.Failure.storageClosed) { try await first.job.ledger.snapshot() }
        let resumed = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        try await resumed.job.runOpportunity()
        let after = try #require(try await resumed.job.ledger.store.currentOperations([photo.id], namespace: resumed.job.ledger.namespace).first)
        #expect(before.id == after.id && after.delivery == .importedVerified)
        let copies = fixture.session.library.albumMembers()
        try await resumed.job.runOpportunity()
        #expect(fixture.session.library.albumMembers() == copies && copies.count == 1)
        let receipt = try #require(after.receipt), context = try #require(resumed.job.bindingContext)
        let cancel = BackupAPI.Command(operationID: UUID(), version: receipt.version, action: .cancel)
        let accepted = try await context.remote.command(requestID: receipt.requestID, cancel)
        let retry = try await context.remote.command(requestID: receipt.requestID,
            .init(operationID: UUID(), version: receipt.version, action: .retry))
        let replay = try await context.remote.command(requestID: receipt.requestID, cancel)
        #expect(replay == accepted && retry.revision > accepted.revision)
        await resumed.library.stopAndWait()
        try await resumed.closeDemoStore()
    }

    @Test func keepingAnOriginalDoesNotDeleteASameIDCompactCopyThatChanged() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photo = try sample(fixture.session.library, "photo")
        #expect(await model.job.enqueue([photo.id]) == [photo.id])
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        let entry = try #require(try await model.job.ledger.entry(for: photo.id))
        let copy = try #require(fixture.session.library.demoItem(entry.compactIdentifier))
        try Data("a newer compact edit".utf8).write(to: copy.main)
        let before = fixture.asked.all.count
        await #expect(throws: BackupStageFailure.self) {
            try await BackupKeeper(ledger: model.job.ledger, photos: fixture.session.library).keep([photo.id])
        }
        #expect(fixture.asked.all.count == before)
        #expect(fixture.session.library.existing([photo.id, entry.compactIdentifier], includeHidden: true).count == 2)
        await model.library.stopAndWait()
        try await model.closeDemoStore()
    }

    private func withDurablePhotos(
        count: Int,
        exercise: @MainActor (Fixture, AppModel, [DemoSample]) async throws -> Void
    ) async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        do {
            let client = try await fixture.pairedClient()
            try model.settings.finishPairing(serverURL: DemoServer.baseURL,
                response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
            let photos = Array(fixture.session.library.samples.filter { $0.kind == "photo" }.prefix(count))
            try #require(photos.count == count)
            let ids = Set(photos.map(\.id))
            try #require(await model.job.enqueue(photos.map(\.id)) == ids)
            try await model.job.runOpportunity()
            try await model.job.runOpportunity()
            let entries = try await model.job.ledger.snapshot()
            try #require(ids.allSatisfy { entries[$0]?.verifiedCompact == true })
            await model.library.stopAndWait()
            try await exercise(fixture, model, photos)
        } catch {
            await model.library.stopAndWait()
            try? await model.closeDemoStore()
            throw error
        }
        try await model.closeDemoStore()
    }

    enum CompactChange: CaseIterable, Sendable { case deleted, changed }

    @Test(arguments: CompactChange.allCases)
    func originalRemovalRechecksAnEarlierCompactAfterAnotherItemsRemoteProof(_ change: CompactChange) async throws {
        try await withDurablePhotos(count: 2) { fixture, model, photos in
            let library = fixture.session.library, ledger = model.job.ledger
            var context = try #require(model.job.bindingContext)
            let barrier = OneShotBarrier(pauseAt: 2)
            let remote = ControlledRemote(context.remote, beforeVerify: { _ in await barrier.pause() })
            context.remote = remote
            let remover = DurableOriginalRemover(context: context, ledger: ledger, photos: library, batchLimit: 2)
            let candidates = try await remover.candidates(only: Set(photos.map(\.id)))
            try #require(candidates.count == 2)
            let removal = Task {
                try await remover.removeEligible(limit: nil, only: Set(photos.map(\.id)), progress: { _ in })
            }
            do {
                try await eventually { await barrier.arrivals == 2 }
                // The first complete proof succeeded; a different item's proof is still suspended.
                let proved = await remote.verified
                try #require(proved.count == 1)
                let first = try #require(candidates.first { $0.entry.version == proved[0] })
                let second = try #require(candidates.first { $0.original != first.original })
                let secondName = try #require(library.describe(second.original)?.name)
                let compactID = first.entry.compactIdentifier
                let before = try library.sourceGeneration(compactID)
                switch change {
                case .deleted:
                    try await library.delete([compactID])
                    #expect(library.item(compactID) == nil)
                case .changed:
                    let compact = try #require(library.demoItem(compactID))
                    var edited = try Data(contentsOf: compact.main)
                    edited.append(0)
                    try edited.write(to: compact.main)
                    #expect(try library.sourceGeneration(compactID) != before)
                }
                let questions = fixture.asked.all.count
                await barrier.release()
                let report = try await removal.value
                #expect(report.removed == [secondName])
                #expect(report.blocked.count == 1 && !report.cancelled)
                #expect(report.freedBytes == second.entry.originalBytes)
                #expect(library.existing(photos.map(\.id), includeHidden: true) == [first.original])
                #expect(library.item(second.entry.compactIdentifier) != nil)
                #expect(fixture.asked.all.count == questions + 1)
                let effect = try #require(try await ledger.store.effects(namespace: ledger.namespace, unfinished: false)
                    .first { $0.kind == .removeOriginal })
                #expect(effect.phase == .verified && effect.approvals.count == 2)
                #expect(effect.approvals.first { $0.compact.identifier == compactID }?.compact == before)
                #expect(effect.submitted == [second.original],
                        "A previously checked but now invalid pair must never be submitted for original deletion")
            } catch {
                await barrier.release()
                _ = try? await removal.value
                throw error
            }
        }
    }

    enum KeepPersistenceFault: CaseIterable, Sendable {
        case recordPhotosSuccess, completeDecision

        var trigger: String {
            switch self {
            case .recordPhotosSuccess:
                """
                CREATE TRIGGER fail_keep_persistence BEFORE UPDATE OF phase ON photo_effects
                WHEN NEW.kind = 'keepOriginal' AND NEW.phase = 'created'
                BEGIN SELECT RAISE(ABORT, 'injected Photos outcome write failure'); END
                """
            case .completeDecision:
                """
                CREATE TRIGGER fail_keep_persistence BEFORE INSERT ON decisions WHEN NEW.kept = 1
                BEGIN SELECT RAISE(ABORT, 'injected Keep Original finalization failure'); END
                """
            }
        }
    }

    @Test(arguments: KeepPersistenceFault.allCases)
    func keepOriginalSurfacesPersistenceFailureAndReconcilesAfterRestartWithoutDeletingAgain(
        _ fault: KeepPersistenceFault
    ) async throws {
        try await withDurablePhotos(count: 1) { fixture, model, photos in
            let library = fixture.session.library, ledger = model.job.ledger, store = ledger.store
            let original = try #require(photos.first).id
            let mapping = try #require(try await store.mappings(namespace: ledger.namespace)[original])
            let compactID = mapping.entry.compactIdentifier
            let generation = try library.sourceGeneration(original)
            let questions = fixture.asked.all.count
            // SQLite aborts the real transaction, not a stand-in for the keeper's result.
            let trigger = fault.trigger
            try await store.mutateState { @Sendable connection in try connection.execute(trigger) }
            await #expect(throws: BackupDatabase.Failure.self) {
                try await BackupKeeper(ledger: ledger, photos: library).keep([original])
            }
            #expect(fixture.asked.all.count == questions + 1)
            #expect(library.existing([original, compactID], includeHidden: true) == [original])
            #expect(try library.sourceGeneration(original) == generation)
            let intent = try #require(try await store.effects(namespace: ledger.namespace).first { $0.kind == .keepOriginal })
            #expect(intent.phase == (fault == .recordPhotosSuccess ? .uncertain : .created))
            #expect(intent.problem != nil && intent.mappings.map(\.id) == [mapping.id])
            #expect(intent.approvals.map(\.original) == [generation])
            #expect(intent.submitted == (fault == .recordPhotosSuccess ? [] : [compactID]))
            #expect(try await store.mappings(namespace: ledger.namespace)[original]?.id == mapping.id)
            #expect(try await ledger.decisions().isEmpty)
            let rolledBack = try await store.readState { @Sendable connection in
                try connection.rows("SELECT 1 FROM legacy_backed_up").isEmpty
            }
            #expect(rolledBack, "A failed finalization must roll back even the writes before its decision")

            try await store.close()
            let reopened = BackupStore(directory: store.files.root,
                legacyURL: fixture.session.folder.appendingPathComponent("ledger.json"),
                namespace: ledger.namespace, processID: UUID())
            do {
                try await reopened.open()
                #expect(try await reopened.effect(intent.id) == intent)
                try await reopened.mutateState { @Sendable connection in
                    try connection.execute("DROP TRIGGER fail_keep_persistence")
                }
                let resumedLedger = CompactLedger(store: reopened, namespace: ledger.namespace)
                let asked = fixture.asked
                let resumedPhotos = DemoLibrary(folder: library.folder, media: fixture.media, ask: { asked.ask($0) })
                #expect(resumedPhotos.existing([original, compactID], includeHidden: true) == [original])
                let keeper = BackupKeeper(ledger: resumedLedger, photos: resumedPhotos)
                try await keeper.reconcile()
                let completed = try #require(try await reopened.effect(intent.id))
                #expect(completed.phase == .verified && completed.submitted == [compactID])
                #expect(try await resumedLedger.entry(for: original) == nil)
                #expect(try await resumedLedger.decisions() == [original])
                let kept = try #require(try await resumedLedger.backedUpSnapshot()[original])
                #expect(kept.kept == true && kept.version == mapping.proof?.version && kept.origin == mapping.origin)
                #expect(kept.originalBytes == mapping.entry.originalBytes && kept.operationID != nil)
                #expect(try resumedPhotos.sourceGeneration(original) == generation)
                #expect(try await reopened.effects(namespace: ledger.namespace).isEmpty)
                #expect(!(try await keeper.keep([original])))
                try await keeper.reconcile()
                #expect(try await reopened.effect(intent.id) == completed)
                #expect(try await reopened.effects(namespace: ledger.namespace, unfinished: false).count == 1)
                #expect(fixture.asked.all.count == questions + 1, "Recovery must not ask Photos to delete again")
                try await reopened.close()
            } catch {
                try? await reopened.close()
                throw error
            }
        }
    }

    @Test func legacyCatalogChecksNeverAuthorizePhotoActionsAndDoNotRunAutomaticallyInTheDemo() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let ids = Array(fixture.session.library.allIdentifiers().prefix(6))
        try #require(ids.count == 6)
        var records: [String: CompactLedger.Entry] = [:]
        for index in 0..<3 {
            let original = index == 2 ? CompactLedger.elsewhere(ids[index + 3]) : ids[index]
            records[original] = .init(compactIdentifier: ids[index + 3], originalBytes: 100, compactBytes: 10,
                savedAt: Date(), serverAssetID: Fingerprint.sha256(of: Data("legacy-\(index)".utf8)))
        }
        try await model.job.ledger.record(records)
        await model.library.refresh()
        #expect(model.library.loaded && model.library.ready.count == 0 && model.library.freeUpOffer == nil)
        #expect(try await model.job.ledger.projection().legacyChecks.isEmpty)
        let context = try #require(model.job.bindingContext)
        let candidates = LegacyCheck.candidates(try await model.job.ledger.projection()) { _ in .photo }
        let matches = candidates.map {
            ServerAPI.CopyLookupResponse.Match(sha256: $0.asset, assetID: $0.asset, role: .photo,
                isOriginal: true, originalsVerified: true, originalBytes: $0.bytes)
        }
        // Stand in for a catalog answer to exercise the action gates, not the demo scheduler.
        try await LegacyCheck.run(candidates.filter { $0.item != ids[1] }, ledger: model.job.ledger,
            scope: context.binding.id.uuidString, origin: context.binding.origin,
            lookup: { _ in matches }, current: { true }, serverOrigin: { context.binding.origin })
        let checked = try await model.job.ledger.projection()
        #expect(checked.legacyConfirmed(scope: context.binding.id.uuidString, origin: context.binding.origin).count == 2)
        let remover = try #require(model.job.remover())
        #expect(try await remover.candidates().isEmpty, "Neither confirmed nor unconfirmed legacy pairs are candidates")
        let removal = try await remover.removeEligible(limit: nil, only: nil, progress: { _ in })
        #expect(removal.removed.isEmpty)
        let restorer = try #require(model.job.restorer())
        let items = records.map { key, entry in
            OriginalRestorer.Item(key: key, compact: entry.compactIdentifier,
                                 serverAssetID: entry.serverAssetID!, originalBytes: entry.originalBytes)
        }
        let report = await restorer.restore(items, progress: { _ in })
        #expect(report.restored.isEmpty && report.problems.count == 3)
        #expect(report.problems.allSatisfy { $0.contains("Server › Existing Library › Find Compact Copies") })
        #expect(fixture.asked.all.isEmpty, "A catalog observation must not reach a Photos mutation")
        await model.library.refreshGrid()
        #expect(model.library.legacyNotice == nil)
        #expect(model.library.library.state.cells.allSatisfy { !$0.legacy }, "Demo presentation is unchanged")
        #expect(try await model.job.ledger.store.operations().isEmpty)
        await model.library.stopAndWait()
        try await model.closeDemoStore()
    }

    @Test func copyFinderRevalidatesThroughTheRealV2WireContractWithoutUploadingOrInventingHistoricalProvenance() async throws {
        let fixture = try await Fixture.make()
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: false, listens: false))
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
            response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
            pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photo = try sample(fixture.session.library, "photo")
        #expect(await model.job.enqueue([photo.id]) == [photo.id])
        try await model.job.runOpportunity()
        try await model.job.runOpportunity()
        let originalEntry = try #require(try await model.job.ledger.entry(for: photo.id))
        let source = try #require(fixture.session.library.demoItem(photo.id))
        let metadata = try fixture.session.library.backupMetadata(photo.id)
        let descriptors = try await fixture.session.library.resourceFingerprints(photo.id)
        let originalFiles = try source.files.map { role, url in
            PreparedPhotoResource(fileID: UUID(), url: url,
                descriptor: try #require(descriptors.first { $0.role == role }))
        }
        try await fixture.session.library.delete([photo.id])
        let context = try #require(model.job.bindingContext)
        let recovery = BackupStore(directory: fixture.folder.appendingPathComponent("copy-recovery"), legacyURL: nil)
        try await recovery.bind(context.binding)
        try await recovery.rememberBinding(context.binding.id, information: context.information)
        let ledger = CompactLedger(store: recovery)
        let finderURL = fixture.folder.appendingPathComponent("copy-recovery-finder.json")
        let finder = CopyFinder(url: finderURL, photos: fixture.session.library)
        let before = try await client.storage()
        await finder.run(lookup: { try await client.lookupCopies($0) }, ledger: ledger, context: context)
        #expect(finder.error == nil && finder.summary?.found == 1 && finder.summary?.readyToFree == 0)
        let key = CompactLedger.elsewhere(originalEntry.compactIdentifier)
        let entry = try #require(try await ledger.entry(for: key))
        #expect(entry.verifiedCompact && entry.revalidatedCopy == true && entry.origin == context.binding.origin)
        #expect(entry.version?.manifestID == originalEntry.version?.manifestID)
        let state = LibraryState(library: fixture.session.library.allIdentifiers(), ledger: try await ledger.snapshot(),
            album: fixture.session.library.albumMembers(), job: [:], origin: context.binding.origin)
        #expect(state.cells(.all).first { $0.id == entry.compactIdentifier }?.badge == .backedUp)
        let remover = DurableOriginalRemover(context: context, ledger: ledger, photos: fixture.session.library)
        #expect(try await remover.candidates(only: nil).isEmpty)
        var checking = context
        checking.session.id = UUID()
        checking.session.identifier = "foreground.copy-recovery"
        try await recovery.registerSession(checking.session)
        let coordinator = BackupCoordinator(store: recovery, photos: fixture.session.library, namespace: ledger.namespace)
        try await coordinator.activate(checking, policy: .init(maximumTransientBytes: 100_000_000,
            minimumAvailableBytes: 0, finalizationReserveBytes: 1_000_000, maximumTransfers: 1))
        let count = try await recovery.operations().count
        await #expect(throws: BackupStageFailure.self) {
            _ = try await coordinator.admit([entry.compactIdentifier], compact: true, trigger: .manual)
        }
        #expect(try await recovery.operations().count == count)
        try await coordinator.stopAndWait()

        // A later original must match every resource; it is linked using the same real proof
        // contract, not by turning a legacy asset ID into a trusted deletion record.
        let restored = try await fixture.session.library.restoreResources(originalFiles, metadata: metadata)
        await finder.run(lookup: { try await client.lookupCopies($0) }, ledger: ledger, context: context)
        #expect(finder.error == nil && finder.summary?.readyToFree == 1)
        let paired = try #require(try await ledger.entry(for: restored))
        #expect(paired.verifiedCompact && paired.compactIdentifier == entry.compactIdentifier)
        #expect(try await ledger.entry(for: key) == nil)
        #expect(try await remover.candidates(only: [restored]).count == 1)
        #expect(try await client.storage().storedBytes == before.storedBytes)
        let operations = try await recovery.operations()
        let receipts = try await context.remote.snapshot(continuation: nil).receipts
        let reloaded = CopyFinder(url: finderURL, photos: fixture.session.library)
        await reloaded.run(lookup: { try await client.lookupCopies($0) }, ledger: ledger, context: context)
        #expect(reloaded.total == 0)
        #expect(try await recovery.operations().count == operations.count)
        #expect(try await context.remote.snapshot(continuation: nil).receipts.count == receipts.count)

        // A full compact changed under the same ID cannot cause a Photos deletion, even though
        // a previously verified canonical badge still exists.
        let copy = try #require(fixture.session.library.demoItem(paired.compactIdentifier))
        var changed = try Data(contentsOf: copy.main)
        changed[0] ^= 1
        try changed.write(to: copy.main)
        let questions = fixture.asked.all.count
        let report = try await remover.removeEligible(limit: nil, only: [restored], progress: { _ in })
        #expect(report.removed.isEmpty && !report.blocked.isEmpty)
        #expect(fixture.asked.all.count == questions)
        #expect(fixture.session.library.existing([restored], includeHidden: true) == [restored])
        try await recovery.close()
        await model.library.stopAndWait()
        try await model.closeDemoStore()
    }

    @Test func durablePreparationIsBoundedAndUncertainImportsRequireAUniqueCompleteMatch() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.session.library
        let photo = try sample(library, "photo")
        let files = BackupFiles(root: fixture.folder.appendingPathComponent("prepared"))
        try files.prepare()
        let id = UUID(), directory = try files.prepareStaging(operationID: id)
        let size = try library.preparationBytes(photo.id, mode: .files)
        await #expect(throws: PhotoLibrary.Failure.self) {
            try await library.prepareBackup(photo.id, mode: .files, directory: directory,
                                            maximumBytes: size - 1, progress: { _ in })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let observation = try library.observePhotosEffect(restoring: false)
        let prepared = try await library.prepareBackup(photo.id, mode: .files, directory: directory,
                                                       maximumBytes: size, progress: { _ in })
        for resource in prepared.resources {
            #expect(resource.url == files.stagedFile(operationID: id, fileID: resource.fileID))
        }
        #expect(PhotoKitSource.sameResources(prepared.manifest.resources, try await library.resourceFingerprints(photo.id)))
        let first = try await library.importCompact(prepared.resources, metadata: prepared.metadata)
        guard case .unique(let recovered, _) = try await library.reconcilePhotosEffect(
            expected: prepared.manifest.resources, observation: observation, createdIdentifier: nil)
        else { Issue.record("The single complete import wasn't recovered"); return }
        #expect(recovered == first)

        let next = try files.prepareStaging(operationID: UUID())
        let again = try await library.prepareBackup(photo.id, mode: .files, directory: next,
                                                    maximumBytes: size, progress: { _ in })
        _ = try await library.importCompact(again.resources, metadata: again.metadata)
        guard case .blocked = try await library.reconcilePhotosEffect(
            expected: prepared.manifest.resources, observation: observation, createdIdentifier: nil)
        else { Issue.record("Ambiguous complete matches must not be guessed"); return }
        guard case .unique(let known, _) = try await library.reconcilePhotosEffect(
            expected: prepared.manifest.resources, observation: observation, createdIdentifier: first)
        else { Issue.record("The recorded creation fact should remain usable"); return }
        #expect(known == first)
    }

    /// The samples are drawn or cloned for this launch: 30 photos and videos over several years, a Live Photo with
    /// its motion, videos, a screenshot; oldest first, with months for the grid's headers.
    @Test func samplesAreListedOldestFirst() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.session.library
        #expect(library.samples.count == 30)
        let contents = library.contents()
        #expect(contents.ids.count == library.samples.count && contents.ids.count >= 25)
        let dates = contents.ids.compactMap { contents.media[$0]?.created }
        #expect(dates == dates.sorted() && Set(contents.months.values).count >= 6)
        #expect(contents.media.values.contains { $0.kind == .livePhoto } && contents.media.values.filter { $0.kind == .video }.count >= 2)
        #expect(library.samples.contains { $0.screenshot == true })
        let live = try sample(library, "live_photo")
        #expect(library.demoItem(live.id)?.motion != nil)
        #expect(contents.album.isEmpty && library.authorization() == .authorized)
    }

    /// Backing up a photo, a video and the Live Photo: uploaded in pieces and checked on the pretend
    /// server, compact copies made smaller (a photo shrunk; a video's and the Live Photo's from the app),
    /// recorded in the ledger, and shown in the library in their originals' places.
    @Test func backingUpMakesCompactCopies() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.session.library
        let client = try await fixture.pairedClient()
        let compactor = DemoCompactor(client: client, library: library, ledger: fixture.ledger, pollInterval: .zero)
        let progress = Messages()
        for kind in ["photo", "video", "live_photo"] {
            let original = try sample(library, kind)
            let outcome = try await compactor.compact(original.id, compactNow: true) { progress.add($0) }
            guard case .saved(let copy, let originalBytes, let compactBytes) = outcome else {
                Issue.record("\(kind): \(outcome)")
                continue
            }
            #expect(compactBytes > 0 && compactBytes < originalBytes, "\(kind): \(compactBytes) of \(originalBytes)")
            #expect(library.isCopy(copy) && library.demoItem(copy)?.creationDate == original.created)
            let entry = try #require(try await fixture.ledger.entry(for: original.id))
            #expect(entry.compactIdentifier == copy && entry.serverAssetID != nil)
            // Again: it already has its compact copy.
            #expect(try await compactor.compact(original.id, compactNow: true) { _ in } == .unchanged("Already has a compact copy"))
        }
        #expect(["Uploading photo", "Uploading video", "Uploading motion"].allSatisfy { label in progress.all.contains { $0.hasPrefix(label) } }
                 && progress.all.contains("Compressing on server"), "\(progress.all)")
        #expect(library.albumMembers().count == 3)
        let assets = await fixture.session.server.snapshot.assets.values
        #expect(assets.count == 3 && assets.allSatisfy { $0.state == .imported && $0.resources.allSatisfy { $0.state == .verified } })
        let live = try #require(library.demoItem(library.albumMembers().first { library.demoItem($0)?.kind == .livePhoto } ?? ""))
        #expect(live.motion != nil, "the Live Photo's copy lost its motion")
    }

    /// Free Up Space checks each original with the pretend server through the real deletion gate, asks
    /// with the demo's question (saying nothing is deleted), and then the originals leave only the demo.
    /// Saying no keeps everything. Restore Original brings one back and its compact copy goes.
    @Test func freeingUpAndRestoringOnlyChangeTheDemo() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.session.library
        let client = try await fixture.pairedClient()
        let compactor = DemoCompactor(client: client, library: library, ledger: fixture.ledger, pollInterval: .zero)
        let photos = library.samples.filter { $0.kind == "photo" }.prefix(3)
        for photo in photos { _ = try await compactor.compact(photo.id, compactNow: true) { _ in } }
        let remover = DemoRemover(client: client, library: library, ledger: fixture.ledger)
        #expect(try await remover.candidates().isEmpty, "Unversioned legacy records must require recovery")
        #expect(try await remover.removeEligible(limit: nil, only: nil) { _ in }.removed.isEmpty)
    }

    @Test func legacyRestorationPreservesTheOriginalBytesWithoutManufacturingProvenance() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.session.library
        let client = try await fixture.pairedClient()
        let compactor = DemoCompactor(client: client, library: library, ledger: fixture.ledger, pollInterval: .zero)
        let photos = Array(library.samples.filter { $0.kind == "photo" }.prefix(3))
        for photo in photos { _ = try await compactor.compact(photo.id, compactNow: true) { _ in } }

        fixture.asked.answer = false
        do { try await library.delete(photos.map(\.id)) } catch {}
        #expect(library.existing(photos.map(\.id), includeHidden: true).count == 3)

        fixture.asked.answer = true
        try await library.delete(Array(photos.prefix(2).map(\.id)))
        #expect(fixture.asked.all.last?.message.contains("nothing is deleted") == true)
        #expect(library.existing(photos.map(\.id), includeHidden: true).count == 1)
        // The drawn originals are still there: only the demo's record changed.
        #expect(photos.allSatisfy { FileManager.default.fileExists(atPath: fixture.media.appendingPathComponent($0.files["photo"]!).path) })

        let freed = try #require(photos.first { !library.existing([$0.id], includeHidden: true).contains($0.id) })
        let entry = try #require(try await fixture.ledger.entry(for: freed.id))
        let restorer = DemoRestorer(client: client, library: library, ledger: fixture.ledger)
        let restored = await restorer.restore([.init(key: freed.id, compact: entry.compactIdentifier,
                                                      serverAssetID: entry.serverAssetID!, originalBytes: entry.originalBytes)]) { _ in }
        #expect(restored.restored == [freed.id] && restored.problems.isEmpty && !restored.copiesKept)
        #expect(library.demoItem(freed.id) != nil && library.demoItem(entry.compactIdentifier) == nil)
        #expect(try await fixture.ledger.backedUpSnapshot()[freed.id]?.kept == true)
    }

    /// The same backup gives the same files and fingerprints every time (no randomness in what's shown).
    @Test func outcomesAreTheSameEachTime() async throws {
        var results: [[String]] = []
        for _ in 0..<2 {
            let fixture = try await Fixture.make()
            let library = fixture.session.library
            let client = try await fixture.pairedClient()
            let compactor = DemoCompactor(client: client, library: library, ledger: fixture.ledger, pollInterval: .zero)
            let video = try sample(library, "video")
            _ = try await compactor.compact(video.id, compactNow: true) { _ in }
            let assets = await fixture.session.server.snapshot.assets.values.sorted { $0.id < $1.id }
            results.append(assets.flatMap { [$0.id] + $0.compact.map(\.sha256) })
        }
        #expect(results[0] == results[1] && !results[0].isEmpty)
    }

    /// An upload that doesn't match its fingerprint is refused, as the real server does.
    @Test func mismatchedUploadIsRefused() async throws {
        let fixture = try await Fixture.make()
        let client = try await fixture.pairedClient()
        let file = fixture.folder.appendingPathComponent("photo.jpg")
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1000).write(to: file)
        let wrong = String(repeating: "a", count: 64)
        let request = ServerAPI.RegisterAssetRequest(kind: .photo, captureDate: nil,
                                                     resources: [.init(role: .photo, filename: "photo.jpg", size: 1000, sha256: wrong)])
        _ = try await client.register(request)
        await #expect(throws: ServerClient.Failure.self) {
            try await client.upload(file, assetID: wrong, role: .photo, size: 1000) { _ in }
        }
        #expect(await fixture.session.server.snapshot.assets[wrong]?.resources.first?.state == .mismatch)
    }

    /// The demo's model keeps its settings, pairing and records apart: the person's own settings and
    /// Keychain aren't touched, and leaving deletes the demo's folder and settings and nothing else.
    @Test func demoStateIsKeptApartAndWiped() async throws {
        let fixture = try await Fixture.make()
        let own = UserDefaults.standard.object(forKey: "onboardingComplete") as? Bool
        let model = AppModel(demo: fixture.session, premium: Premium(ownBuild: true, listens: false))
        #expect(model.settings.isDemo && model.library.library.catalog != nil)
        model.settings.onboardingComplete = true
        let client = try await fixture.pairedClient()
        try model.settings.finishPairing(serverURL: DemoServer.baseURL,
                                          response: .init(deviceID: "demo-iphone", token: client.token!, server: DemoServer.info),
                                          pins: ServerPins(pins: [DemoServer.fingerprint], source: "code"))
        #expect(model.settings.isPaired && model.settings.client?.session === DemoServer.session)
        #expect(Keychain.token(for: DemoServer.baseURL.absoluteString) == nil, "the demo's token went to the Keychain")
        #expect(UserDefaults.standard.object(forKey: "onboardingComplete") as? Bool == own, "the demo changed the app's own setting")
        #expect(UserDefaults.standard.object(forKey: "serverURL") as? URL != DemoServer.baseURL)
        await model.library.library.reload()
        #expect(model.library.library.count == fixture.session.library.samples.count)

        // Leaving: DemoMode's own folder and settings domain go; the app's own records stay.
        let mine = URL.applicationSupportDirectory.appendingPathComponent("Homespun/demo-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine)
        defer { try? FileManager.default.removeItem(at: mine) }
        try FileManager.default.createDirectory(at: DemoMode.folder, withIntermediateDirectories: true)
        try Data("demo".utf8).write(to: DemoMode.folder.appendingPathComponent("ledger.json"))
        UserDefaults(suiteName: DemoMode.settingsName)?.set(true, forKey: "onboardingComplete")
        DemoMode.wipe()
        #expect(!FileManager.default.fileExists(atPath: DemoMode.folder.path))
        #expect(UserDefaults(suiteName: DemoMode.settingsName)?.object(forKey: "onboardingComplete") == nil)
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    private final class WatchMessages: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [StatusSnapshot] = []
        func receive(_ data: Data) {
            if let value = StatusStore.decode(data) { lock.withLock { values.append(value) } }
        }
        var all: [StatusSnapshot] { lock.withLock { values } }
    }

    @Test func demoStatusReachesWidgetsAndWatchAndLeavingClearsIt() async throws {
        let fixture = try await Fixture.make()
        let ownName = "demo-status-own-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: ownName) }
        let ownSession = DemoSession(folder: fixture.folder.appendingPathComponent("own"),
                                     defaults: UserDefaults(suiteName: ownName)!, pace: 0, media: fixture.media)
        let locked = Premium(ownBuild: false, owned: { false }, testFlightWithoutProduct: { false }, listens: false)
        let own = AppModel(demo: ownSession, premium: locked)
        let demo = AppModel(demo: fixture.session, premium: locked)
        let client = try await fixture.pairedClient()
        try demo.settings.finishPairing(serverURL: DemoServer.baseURL,
                                        response: .init(deviceID: "demo", token: client.token!, server: DemoServer.info),
                                        pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let photo = try sample(fixture.session.library, "photo")
        #expect(await demo.job.enqueue([photo.id]) == [photo.id])
        try await demo.job.runOpportunity()
        try await demo.job.runOpportunity()
        await demo.library.refreshReady()
        await demo.history.load()
        let deadline = ContinuousClock.now + .seconds(10)
        while demo.history.lastBackUp == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let run = try #require(demo.history.lastBackUp)

        let url = fixture.folder.appendingPathComponent("status.json"), messages = WatchMessages()
        let destination = StatusPublisher.Destination(read: { StatusStore.read(from: url) },
                                                       write: { StatusStore.write($0, to: url) }, reload: {},
                                                       send: { data, _ in messages.receive(data) })
        let publisher = StatusPublisher(settings: own.settings, library: own.library, history: own.history,
                                         automatic: own.automatic, premium: locked, destination: destination)
        publisher.showDemo(demo)
        await publisher.publishNow()
        let shown = try #require(StatusStore.read(from: url))
        #expect(shown.demo == true && shown.unlocked && !locked.isUnlocked)
        #expect(shown.server?.name == "Homespun Demo" && shown.server?.reachable == true)
        #expect(shown.ready.count == 1 && shown.ready.bytes == demo.library.ready.bytes && shown.ready.bytes > 0)
        #expect(shown.lastBackup?.count == 1 && shown.lastBackup?.date == run.end)
        #expect(messages.all.last?.sameFacts(as: shown) == true)

        publisher.showDemo(nil)
        await publisher.publishNow()
        let cleared = try #require(StatusStore.read(from: url))
        #expect(cleared.demo == nil && !cleared.unlocked && cleared.server == nil)
        #expect(cleared.ready == .init(bytes: 0, count: 0) && cleared.lastBackup == nil && !cleared.automatic.enabled)
        #expect(messages.all.last?.sameFacts(as: cleared) == true)

        // A terminated process can leave its demo snapshot behind. Welcome clears it too, without
        // starting a PhotoKit-backed library or waiting for setup to finish.
        #expect(StatusStore.write(shown, to: url))
        let relaunched = StatusPublisher(settings: own.settings, library: own.library, history: own.history,
                                          automatic: own.automatic, premium: locked, destination: destination)
        await relaunched.clearDepartedDemo()
        #expect(StatusStore.read(from: url)?.sameFacts(as: cleared) == true)
        #expect(messages.all.last?.sameFacts(as: cleared) == true)
    }

    @Test func demoNeverReplacesAPairedPersonsStatus() async throws {
        let fixture = try await Fixture.make()
        let ownName = "demo-status-paired-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: ownName) }
        let ownSession = DemoSession(folder: fixture.folder.appendingPathComponent("own"),
                                     defaults: UserDefaults(suiteName: ownName)!, pace: 0, media: fixture.media)
        let premium = Premium(ownBuild: true, listens: false)
        let own = AppModel(demo: ownSession, premium: premium)
        try own.settings.finishPairing(serverURL: DemoServer.baseURL,
                                       response: .init(deviceID: "own", token: "own-token", server: DemoServer.info),
                                       pins: .init(pins: [DemoServer.fingerprint], source: "demo"))
        let demo = AppModel(demo: fixture.session, premium: premium)
        let original = StatusSnapshot.sample(), url = fixture.folder.appendingPathComponent("status.json")
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        #expect(StatusStore.write(original, to: url))
        let messages = WatchMessages()
        let publisher = StatusPublisher(settings: own.settings, library: own.library, history: own.history,
                                         automatic: own.automatic, premium: premium,
                                         destination: .init(read: { StatusStore.read(from: url) },
                                                            write: { StatusStore.write($0, to: url) }, reload: {},
                                                            send: { data, _ in messages.receive(data) }))
        publisher.showDemo(demo)
        publisher.showDemo(nil)
        #expect(StatusStore.read(from: url) == original && messages.all.isEmpty)
    }

    /// The demo is found without looking on the network, as Homespun Demo, ready to pair.
    @Test func pretendServerIsFound() async throws {
        let fixture = try await Fixture.make()
        defer { withExtendedLifetime(fixture) {} }
        let discovery = ServerDiscovery(pretend: [(DemoServer.name, DemoServer.baseURL)])
        discovery.start()
        let deadline = Date().addingTimeInterval(10)
        while discovery.ready.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        discovery.stop()
        let found = try #require(discovery.ready.first)
        #expect(found.name == DemoServer.name && found.options?.canApprove == true && found.url == DemoServer.baseURL)
    }

    @Test func demoPairsByCommitRevealAndVerifiesItsIdentity() async throws {
        let fixture = try await Fixture.make()
        defer { withExtendedLifetime(fixture) {} }
        var number: String?
        let paired = try await ServerPairing.approve(url: DemoServer.baseURL, deviceName: "Test iPhone",
            installID: try DefaultsInstallation(defaults: fixture.session.defaults).load().id,
            onNumber: { value, _ in number = value }, confirmNumber: { _ in
                #expect(await fixture.session.server.snapshot.devices.allSatisfy { $0.installID == nil })
                return true
            })
        #expect(number?.count == 6 && paired.pins.pins == [DemoServer.fingerprint])
        let verified = try await ServerPairing.verify(url: DemoServer.baseURL, token: paired.response.token)
        #expect(verified.fingerprint == DemoServer.fingerprint && verified.url.scheme == "https")
    }

    @Test func compareDownloadsThroughItsOwnDemoSession() async throws {
        let fixture = try await Fixture.make()
        let client = try await fixture.pairedClient()
        let original = try sample(fixture.session.library, "photo")
        let compactor = DemoCompactor(client: client, library: fixture.session.library, ledger: fixture.ledger, pollInterval: .zero)
        _ = try await compactor.compact(original.id, compactNow: true) { _ in }
        let entry = try #require(try await fixture.ledger.entry(for: original.id))
        let asset = try #require(entry.serverAssetID)
        let file = try await CompareModel.fetch(client, assetID: asset, role: .photo,
                                                to: fixture.folder.appendingPathComponent("compare"), name: "original.jpg") { _, _ in }
        #expect(try Fingerprint.sha256(of: file) == asset)
    }

    @Test func rejectingTheNumberNeverDisclosesTheInstallationOrCreatesADevice() async throws {
        let fixture = try await Fixture.make()
        do {
            _ = try await ServerPairing.approve(url: DemoServer.baseURL, deviceName: "Test iPhone",
                installID: UUID().uuidString, onNumber: { _, _ in }, confirmNumber: { _ in false })
            Issue.record("An unconfirmed server received an installation identity")
        } catch is ServerPairing.IdentityFailure {}
        #expect(await fixture.session.server.snapshot.devices.allSatisfy { $0.installID == nil && $0.token == nil })
    }

    @Test func rePairSendsThePersistentInstallIDAndConfirmedName() async throws {
        let fixture = try await Fixture.make()
        let installation = DefaultsInstallation(defaults: fixture.session.defaults)
        let original = try installation.load()
        try installation.confirm(name: "Family Phone")
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
                                   tokens: fixture.session.tokens, isDemo: true)
        let link = PairingLink(serverURL: DemoServer.baseURL, code: "DEMO-2468")
        try await settings.pair(link)
        let first = try #require(await fixture.session.server.snapshot.devices.first { $0.token != nil })
        #expect(first.name == "Family Phone" && first.installID == original.id)
        settings.unpair()
        #expect(try settings.pairingIdentity().id == original.id && settings.pairingName == "Family Phone")
        try await settings.pair(link)
        let again = try #require(await fixture.session.server.snapshot.devices.first { $0.token != nil })
        #expect(again.id == first.id && again.name == "Family Phone" && settings.pairingName == "Family Phone")
        #expect(await fixture.session.server.snapshot.devices.filter { $0.token != nil }.count == 1)
    }

    @Test func demoMigratesItsOwnHTTPPairingWithoutReadingTheKeychain() async throws {
        let fixture = try await Fixture.make()
        let old = "http://\(DemoServer.host):8787"
        fixture.session.defaults.set(URL(string: old)!, forKey: "serverURL")
        try fixture.session.tokens.setToken("demo token", for: old)
        let settings = AppSettings(defaults: fixture.session.defaults, photos: fixture.session.library,
                                   tokens: fixture.session.tokens, isDemo: true)
        #expect(settings.serverURL == DemoServer.baseURL && settings.pins?.pins == [DemoServer.fingerprint])
        #expect(fixture.session.tokens.token(for: old) == nil)
        #expect(fixture.session.tokens.token(for: DemoServer.baseURL.absoluteString) == "demo token")
    }

    final class Messages: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []
        func add(_ message: String) { lock.withLock { messages.append(message) } }
        var all: [String] { lock.withLock { messages } }
    }
}
