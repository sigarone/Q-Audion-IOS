import XCTest
import Foundation
@testable import QAudionEngine

/// The call wiring of the contact-voice check, without models, keychain or audio: the session, its latch, the process and the
/// poll, against fake services. The tests wait on the queue of the session (a barrier), never on time.
final class VoiceCallSessionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        VoiceFeature.reset()
    }

    override func tearDown() {
        VoiceFeature.reset()
        super.tearDown()
    }

    // MARK: fakes

    private final class StubVad: TimedVadModel {
        var lastCostNs: Int64 { 1_000 }
        func reset() {}
        func step(_ chunk: [Float]) throws -> Float { 0 }
    }

    private final class StubEmbedder: VoiceWindowEmbedder {
        func embed(window: VoiceWindowResult) throws -> VoiceEmbedding? { nil }
    }

    private final class FakeServices: VoiceServices {
        let config: VoiceEngineConfig
        let lock = NSLock()
        var prepareCalls = 0
        var loadCalls = 0
        var tagDevices: [String] = []
        var updates: [String] = []
        var deletes: [String] = []
        var finished = 0
        var released = 0
        var wipes = 0
        var wipeFails = false
        var staleUpdates = 0
        var staleReads = 0
        /// When set, the write of the end of a call fails with it (a store that cannot be written).
        var updateError: Error?
        /// The signed-in account as the fake store sees it; nil: nobody is signed in.
        var account: String? = "acct-1"
        var threadsWereBackground = true
        var record: TemplateRecord?
        private(set) var budget: VoiceCpuBudget?
        private var generationValue = 0

        var generation: Int {
            lock.lock()
            defer { lock.unlock() }
            return generationValue
        }

        init(config: VoiceEngineConfig) {
            self.config = config
        }

        private func note() {
            if Thread.isMainThread { threadsWereBackground = false }
        }

        func prepare() -> VoicePrepared? {
            lock.lock()
            defer { lock.unlock() }
            note()
            prepareCalls += 1
            if budget == nil { budget = VoiceCpuBudget(cpu: config.engine.cpu) }
            return VoicePrepared(config: config, vad: StubVad(), embedder: StubEmbedder(), model: .ok, release: { [self] in
                lock.lock()
                released += 1
                lock.unlock()
            })
        }

        func currentAccount() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return account
        }

        func loadRecord(contactId: String, cfg: VoiceStateConstants, generation expected: Int) throws -> TemplateRecord? {
            lock.lock()
            defer { lock.unlock() }
            note()
            guard generationValue == expected else {
                staleReads += 1
                throw VoiceStaleCall()
            }
            loadCalls += 1
            return record
        }

        func deviceTag(deviceId: String, generation expected: Int) throws -> Int {
            lock.lock()
            defer { lock.unlock() }
            guard generationValue == expected else {
                staleReads += 1
                throw VoiceStaleCall()
            }
            tagDevices.append(deviceId)
            return 7
        }

        func update(contactId: String, cfg: VoiceStateConstants, generation expected: Int, account expectedAccount: String,
                    _ body: (TemplateRecord?) throws -> TemplateRecord?) throws {
            lock.lock()
            defer { lock.unlock() }
            note()
            guard generationValue == expected, account == expectedAccount else {
                staleUpdates += 1
                throw VoiceStaleCall()
            }
            if let updateError { throw updateError }
            _ = try body(record)
            updates.append(contactId)
        }

        func wipeAll() throws {
            lock.lock()
            defer { lock.unlock() }
            generationValue += 1
            wipes += 1
            if wipeFails { throw VoiceStoreError(.io, "records left") }
        }

        func deleteRecord(contactId: String, generation expected: Int) throws {
            lock.lock()
            defer { lock.unlock() }
            guard generationValue == expected else {
                staleReads += 1
                throw VoiceStaleCall()
            }
            deletes.append(contactId)
        }

        func callFinished() {
            lock.lock()
            finished += 1
            lock.unlock()
        }
    }

    private final class ManualTicker: VoiceTicker {
        var handler: (() -> Void)?
        var stopped = false
        func start(everyMs: Int, queue: DispatchQueue, handler: @escaping () -> Void) { self.handler = handler }
        func stop() { stopped = true }
        func fire(on queue: DispatchQueue) { queue.sync { self.handler?() } }
    }

    private final class FakeSource: VoiceStatsSource {
        var polls = 0
        var next: VoicePollResult = .unavailable
        func pollOnce(_ deliver: @escaping (VoicePollResult) -> Void) {
            polls += 1
            deliver(next)
        }
    }

    private func services() throws -> FakeServices {
        let bundle = try VoiceKat.bundle()
        return FakeServices(config: VoiceEngineConfig(bundle: bundle, cohort: try VoiceScoringKat.cohort()))
    }

    private func binding(device: String? = "dev-1", contact: String = "contact-1") -> VoiceCallBinding {
        VoiceCallBinding(callId: "11111111-2222-3333-4444-555555555555", contactId: contact, peerDeviceId: device,
                         tStartS: 1_790_000_000, utcOffsetS: 3_600)
    }

    private func makeSession(_ fake: FakeServices, _ process: VoiceProcess, binding b: VoiceCallBinding? = nil,
                             ticker: ManualTicker = ManualTicker(), protectedData: ProtectedDataFlag = ProtectedDataFlag())
        -> (VoiceCallSession, ManualTicker) {
        let session = VoiceCallSession(
            binding: b ?? binding(), process: process, ticker: { ticker }, protectedData: protectedData)
        return (session, ticker)
    }

    // MARK: the flag is off

    func testWithTheFlagOffNothingIsCreatedAndNothingIsTouched() throws {
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        XCTAssertFalse(VoiceFeature.isEnabled)
        XCTAssertNil(process.beginCall(binding()))
        process.cancelPostCallWork()
        process.reportBusy(who: "guardian", startNs: 0, endNs: 10)
        let value = VoiceBusy.measure("owner") { 41 + 1 }
        XCTAssertEqual(value, 42)
        VoiceCallWiring.callStarting()
        XCTAssertEqual(fake.prepareCalls, 0)
        XCTAssertEqual(fake.loadCalls, 0)
        XCTAssertTrue(fake.updates.isEmpty)
        XCTAssertNil(fake.budget, "nothing reports to a budget that was never made")
    }

    func testASessionThatIsStartedWithTheFlagOffDoesNothing() throws {
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(fake.prepareCalls, 0, "the engine is not built while the flag is off")
        XCTAssertNil(session.withEngine { $0 })
    }

    // MARK: the engine of a call

    func testMediaStartBuildsTheEngineOnABackgroundQueueWithTheDeviceOfThisCall() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, ticker) = makeSession(fake, process, binding: binding(device: "dev-of-this-call"))
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNotNil(session.withEngine { $0 })
        XCTAssertEqual(fake.tagDevices, ["dev-of-this-call"])
        XCTAssertEqual(fake.loadCalls, 1)
        XCTAssertTrue(fake.threadsWereBackground, "the models and the store are never reached from the main thread")
        XCTAssertNotNil(ticker.handler, "the poll is running")
        // A second call has its own binding: nothing is read from the first.
        let (other, _) = makeSession(fake, process, binding: binding(device: nil, contact: "contact-2"))
        other.mediaStart()
        other.queue.sync {}
        XCTAssertEqual(fake.tagDevices, ["dev-of-this-call"], "a device that is really unknown has no tag and is not a new device")
    }

    func testAFallbackThatComesBeforeMediaStartIsReplayedWhenTheEngineIsBuilt() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let latch = VoiceCallLatch()
        latch.noteFallback() // the call fell back to the data channel before media start
        let (session, _) = makeSession(fake, process)
        latch.attach(session)
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty, "a call that left SRTP hands nothing to the state functions")
        XCTAssertEqual(fake.finished, 1)
    }

    func testWithoutAFallbackTheCallIsHandedToTheStateFunctionsUnderTheContactLock() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, ticker) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(fake.updates, ["contact-1"], "load, end of call and save are one operation of the store")
        XCTAssertEqual(fake.finished, 1)
        XCTAssertTrue(ticker.stopped)
    }

    func testAFallbackAfterMediaStartReachesTheEngine() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let latch = VoiceCallLatch()
        let (session, _) = makeSession(fake, process)
        latch.attach(session)
        session.mediaStart()
        session.queue.sync {}
        latch.noteFallback()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty)
    }

    // MARK: the owner setting, the announcements and the device of the call

    private func announcement(_ seq: Int, allow: Bool = true, withdraw: Bool = false, route: Int = 0) -> VoiceVcons {
        VoiceVcons(seq: seq, allow: allow, withdraw: withdraw, routeClass: route)
    }

    /// A check that does not run for this call (the owner setting off, or no entitlement) leaves the tap off: a buffer from the
    /// renderer is not copied and nothing wakes the queue.
    func testACheckThatGaveUpStopsTheTapAndQueuesNothing() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        process.setOwnerPolicy(ownerOn: { false }, ownerTemplate: { nil })
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        session.rxTap.ingest(samples: [Int16](repeating: 0, count: 480), frames: 480, rateHz: 48_000)
        XCTAssertEqual(session.rxQueue.count, 0, "nothing is queued")
        session.queue.sync {}
        XCTAssertEqual(session.fedBlocks, 0)
        session.callEnded()
        session.queue.sync {}
    }

    func testWithTheOwnerSettingOffNothingIsLoadedReadOrCreated() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        process.setOwnerPolicy(ownerOn: { false }, ownerTemplate: { nil })
        var shown: [VoiceCheckDisplay?] = []
        process.setDisplayHandler { shown.append($0) }
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(fake.prepareCalls, 0, "no model is loaded")
        XCTAssertEqual(fake.loadCalls, 0, "no store is read")
        XCTAssertTrue(fake.tagDevices.isEmpty, "no meta file or key is made for a device tag")
        XCTAssertNil(session.withEngine { $0 })
        XCTAssertEqual(session.announcedFlags, 0)
        XCTAssertTrue(shown.compactMap { $0 }.isEmpty, "no card at all for an account without the check")
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty)
        XCTAssertEqual(fake.finished, 0)
    }

    func testAnEntitledOwnerWhoTurnedTheSettingOffSeesOffForThisCall() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        process.setOwnerPolicy(ownerOn: { false }, ownerTemplate: { nil }, available: { true })
        var shown: [VoiceCheckDisplay?] = []
        process.setDisplayHandler { shown.append($0) }
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(fake.prepareCalls, 0, "nothing is processed")
        XCTAssertEqual(shown.compactMap { $0 }, [.off])
    }

    func testAnAccountWithoutTheEntitlementSeesNoCardAtAll() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        process.setOwnerPolicy(ownerOn: { false }, ownerTemplate: { nil }, available: { false })
        var shown: [VoiceCheckDisplay?] = []
        process.setDisplayHandler { shown.append($0) }
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertTrue(shown.compactMap { $0 }.isEmpty)
    }

    func testWithNoAnnouncementTheCallIsProcessedAndReportsLearning() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNotNil(session.withEngine { $0 }, "processing is not gated on an announcement")
        XCTAssertEqual(session.announcedFlags, VoiceVconsCodec.flagLearning)
    }

    func testAnAllowZeroBlocksTheCheckForTheCall() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        session.peerVcons(announcement(1, allow: false), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertEqual(session.announcedFlags, 0, "nothing is learned or checked")
        XCTAssertTrue(fake.deletes.isEmpty, "allow = 0 deletes nothing")
    }

    func testAWithdrawalDeletesTheRecordOfTheContactAndBlocksTheCall() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.record = VoiceStoreFixtures.record(fake.config.state)
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.announcedFlags, VoiceVconsCodec.flagVerifying)
        session.peerVcons(announcement(2, allow: true, withdraw: true), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertEqual(Set(fake.deletes), ["contact-1"], "the record is deleted (more than once is harmless)")
        XCTAssertEqual(session.announcedFlags, 0)
    }

    func testAWithdrawalThatComesBeforeTheEngineExistsStillDeletesTheRecord() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.peerVcons(announcement(1, allow: true, withdraw: true), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertEqual(fake.deletes, ["contact-1"])
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.announcedFlags, 0, "the announcement that came first blocks the call")
    }

    func testAWithdrawalAfterAnAllowZeroDeletesTheRecord() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.record = VoiceStoreFixtures.record(fake.config.state)
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        session.peerVcons(announcement(1, allow: false), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertTrue(fake.deletes.isEmpty)
        session.peerVcons(announcement(2, allow: false, withdraw: true), wallS: 1_790_000_001)
        session.queue.sync {}
        XCTAssertEqual(Set(fake.deletes), ["contact-1"])
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty, "the end of the call writes nothing back")
    }

    func testAWithdrawalDeletesTheRecordOfAnOwnerWhoIsNotEntitled() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.record = VoiceStoreFixtures.record(fake.config.state)
        let process = processWithMemoryCounters(fake)
        process.setOwnerPolicy(ownerOn: { false }, ownerTemplate: { nil })
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 }, "no engine for this owner")
        session.peerVcons(announcement(1, allow: true, withdraw: true), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertEqual(fake.deletes, ["contact-1"])
    }

    func testAWithdrawalAfterTheEngineGaveUpDeletesTheRecord() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.account = nil // nobody signed in: the engine gives up
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
        fake.account = "acct-1"
        session.peerVcons(announcement(1, allow: true, withdraw: true), wallS: 1_790_000_000)
        session.queue.sync {}
        XCTAssertEqual(fake.deletes, ["contact-1"])
    }

    func testAnAnnouncementThatArrivesBeforeTheSessionIsKeptForIt() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let latch = VoiceCallLatch()
        latch.noteVcons(announcement(1, allow: false), wallS: 1_790_000_000)
        let (session, _) = makeSession(fake, process)
        latch.attach(session)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.announcedFlags, 0)
    }

    func testTheOwnerTemplateIsUsedOnlyWhenItIsAUnitVectorOfTheEmbeddingSize() {
        var unit = [Float](repeating: 0, count: 512)
        unit[3] = 1
        XCTAssertEqual(VoiceCallSession.usableOwnerTemplate(unit), unit)
        XCTAssertNil(VoiceCallSession.usableOwnerTemplate(nil))
        XCTAssertNil(VoiceCallSession.usableOwnerTemplate([1, 0, 0]))
        XCTAssertNil(VoiceCallSession.usableOwnerTemplate([Float](repeating: 1, count: 512)))
        var bad = unit
        bad[0] = .nan
        XCTAssertNil(VoiceCallSession.usableOwnerTemplate(bad))
    }

    // MARK: the post-call work

    func testACancelThatComesBeforeTheEngineExistsStillReachesIt() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        process.cancelPostCallWork() // no engine yet, no session registered by this test's own call
        session.requestPostCancel()
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.postCancelRequested }, true, "work that would start after the cancel is cancelled")
    }

    func testACallStartCancelsThePostCallWorkOfALiveSession() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.postCancelRequested }, false)
        process.cancelPostCallWork()
        XCTAssertEqual(session.withEngine { $0?.postCancelRequested }, true)
    }

    func testAnEndedSessionIsForgottenAndTheBackgroundTaskIsGivenBack() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let tasks = RecordingTasks()
        process.backgroundTasks = tasks
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(tasks.begun, ["voice-post-call"])
        XCTAssertEqual(tasks.ended, [1])
        session.callEnded() // idempotent
        session.queue.sync {}
        XCTAssertEqual(tasks.begun.count, 1)
    }

    private final class RecordingTasks: VoiceBackgroundTasks {
        private let lock = NSLock()
        private var begunValue: [String] = []
        private var endedValue: [Int] = []
        private(set) var expirations: [() -> Void] = []
        var begun: [String] { lock.withLock { begunValue } }
        var ended: [Int] { lock.withLock { endedValue } }
        func begin(name: String, onExpiration: @escaping () -> Void) -> Int? {
            lock.withLock {
                begunValue.append(name)
                expirations.append(onExpiration)
                return begunValue.count
            }
        }
        func end(_ token: Int) { lock.withLock { endedValue.append(token) } }
    }

    /// The system's expiration comes before the post-call work is over: the assertion is given back in the handler, once, and the
    /// end of the post-call work does not give it back again.
    func testTheExpirationHandlerGivesTheAssertionBackOnceAndTheFinishDoesNotGiveItBackAgain() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let tasks = RecordingTasks()
        process.backgroundTasks = tasks
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        // The queue of the session is busy, so the post-call work has not started when the system expires the assertion.
        let gate = DispatchSemaphore(value: 0)
        session.queue.async { gate.wait() }
        session.callEnded()
        XCTAssertEqual(tasks.begun, ["voice-post-call"])
        XCTAssertEqual(tasks.ended, [])
        let expire = try XCTUnwrap(tasks.expirations.first)
        expire()
        XCTAssertEqual(tasks.ended, [1], "ended inside the expiration handler, before the post-call work")
        expire() // the system never calls it twice, but a second call must not end it twice
        gate.signal()
        session.queue.sync {}
        XCTAssertEqual(tasks.ended, [1], "exactly one end for one begin")
        XCTAssertEqual(fake.finished, 1)
    }

    func testAnExpirationAfterTheFinishDoesNotEndTheAssertionAgain() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let tasks = RecordingTasks()
        process.backgroundTasks = tasks
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(tasks.ended, [1])
        try XCTUnwrap(tasks.expirations.first)()
        XCTAssertEqual(tasks.ended, [1])
    }

    func testAnAssertionThatExpiresBeforeBeginReturnsItsTokenIsEndedAsSoonAsTheTokenIsKnown() {
        let tasks = RecordingTasks()
        let hold = VoiceTaskHold(tasks: tasks)
        hold.end() // the expiration came first
        hold.began(5)
        hold.end()
        XCTAssertEqual(tasks.ended, [5])
    }

    // MARK: the account of the call and the hold at the start

    func testTheFinalizerRefusesToWriteIntoAnotherAccountThanTheOneTheCallStartedWith() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        fake.account = "acct-2" // another account signed in during the call, without a wipe
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty, "the record of account 1 is not written into the store of account 2")
        XCTAssertEqual(fake.staleUpdates, 1)
    }

    func testTheFinalizerWritesWhenTheAccountIsTheSame() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(fake.updates, ["contact-1"])
        XCTAssertEqual(fake.staleUpdates, 0)
    }

    func testACallThatStartsWithNobodySignedInRunsNoCheck() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.account = nil
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
        XCTAssertEqual(fake.loadCalls, 0)
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(fake.finished, 1, "the models are given back")
    }

    func testTheReadsOfTheStartOfACallCarryTheGenerationAndAWipeBeforeThemEndsTheCheck() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let stale = fake.generation
        try fake.wipeAll()
        XCTAssertThrowsError(try fake.loadRecord(contactId: "c", cfg: try VoiceKat.bundle().state, generation: stale)) {
            XCTAssertTrue($0 is VoiceStaleCall)
        }
        XCTAssertThrowsError(try fake.deviceTag(deviceId: "d", generation: stale))
        XCTAssertThrowsError(try fake.deleteRecord(contactId: "c", generation: stale))
        XCTAssertEqual(fake.staleReads, 3)
    }

    func testACallThatIsOnHoldWhenTheEngineStartsBeginsHeldAndOnlyAChangeIsPassedAfter() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart(held: true)
        session.queue.sync {}
        XCTAssertEqual(session.holdEventsFed, 1, "the engine starts from the real hold state")
        session.holdChanged(true)
        session.queue.sync {}
        XCTAssertEqual(session.holdEventsFed, 1, "the same state is not passed again")
        session.holdChanged(false)
        session.queue.sync {}
        XCTAssertEqual(session.holdEventsFed, 2)
    }

    func testAHoldThatChangesBetweenTheCallToMediaStartAndTheEngineIsNotLost() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        let gate = DispatchSemaphore(value: 0)
        session.queue.async { gate.wait() }
        session.mediaStart(held: false)
        session.holdChanged(true) // before the engine exists
        gate.signal()
        session.queue.sync {}
        XCTAssertEqual(session.holdEventsFed, 1)
        XCTAssertEqual(session.withEngine { $0 == nil }, false)
    }

    func testAWipeOfTheDailyCountersAfterTheCallBeganLeavesNoDayOfThatCall() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding(contact: "alice-contact-id")))
        session.mediaStart()
        session.queue.sync {}
        process.daily.wipe() // the wipe of the account lands between the forgetting of the session and the daily write
        session.callEnded()
        session.queue.sync {}
        let later = process.daily.dueLines(nowS: Int(Date().timeIntervalSince1970) + 3 * 86_400, utcOffsetS: 0)
        XCTAssertTrue(later.isEmpty, "a call that began before the wipe adds nothing to the counters after it")
    }

    // MARK: the poll

    func testEveryTickAsksTheSourceOnceAndAFaultReachesTheEngine() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, ticker) = makeSession(fake, process)
        let source = FakeSource()
        session.attachStatsSource(source)
        session.mediaStart()
        session.queue.sync {}
        source.next = .unavailable
        ticker.fire(on: session.queue)
        ticker.fire(on: session.queue)
        session.queue.sync {}
        XCTAssertEqual(source.polls, 2)
        source.next = .fault(.severalAudioRows)
        ticker.fire(on: session.queue)
        session.queue.sync {}
        XCTAssertEqual(source.polls, 3)
    }

    func testAPollIsNotHeldBackByALockedPhoneButByTheGovernorOnly() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let locked = ProtectedDataFlag()
        locked.set(isAvailable: false)
        let (session, ticker) = makeSession(fake, process, protectedData: locked)
        let source = FakeSource()
        session.attachStatsSource(source)
        session.mediaStart()
        session.queue.sync {}
        ticker.fire(on: session.queue)
        XCTAssertEqual(source.polls, 1, "the poll reads the call's statistics, not storage: the lock does not hold it back")
        XCTAssertEqual(session.heldBackPolls, 0)
    }

    // MARK: the tap

    func testBlocksOfTheTapReachTheEngineOnTheWorkerAndNeverBeforeMediaStart() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.rxTap.ingest(samples: [Int16](repeating: 100, count: 480), frames: 480, rateHz: 48_000)
        session.queue.sync {}
        XCTAssertEqual(session.fedBlocks, 0, "a block before media start is discarded")
        session.mediaStart()
        session.queue.sync {}
        for _ in 0..<5 {
            session.rxTap.ingest(samples: [Int16](repeating: 100, count: 480), frames: 480, rateHz: 48_000)
        }
        session.queue.sync {}
        XCTAssertEqual(session.fedBlocks, 5)
    }

    func testBlocksReachTheEngineWhileTheProtectedDataIsUnreadable() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let locked = ProtectedDataFlag()
        locked.set(isAvailable: false)
        let (session, _) = makeSession(fake, process, protectedData: locked)
        session.mediaStart()
        session.queue.sync {}
        for _ in 0..<3 {
            session.rxTap.ingest(samples: [Int16](repeating: 5, count: 480), frames: 480, rateHz: 48_000)
        }
        session.queue.sync {}
        XCTAssertEqual(session.fedBlocks, 3, "a locked phone does not stop the open speech session")
    }

    // MARK: the effect of a withdrawal

    func testTheDeleteEffectDeletesTheRecordOfThatContactThroughTheServices() throws {
        let fake = try services()
        let listener = VoiceSessionEffectListener(contactId: "contact-9", services: fake)
        listener.onEffect(5, .deleteRecord)
        XCTAssertEqual(fake.deletes, ["contact-9"])
    }

    // MARK: the busy time of the other models

    func testTheOtherModelsReportTheirBusyTimeToTheBudgetOfTheEngineWhenTheCheckIsOn() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        _ = process.services.prepare() // the budget exists once a call prepared the check
        let budget = try XCTUnwrap(fake.budget)
        XCTAssertEqual(budget.total(100), 0)
        process.reportBusy(who: "guardian", startNs: 10, endNs: 60)
        XCTAssertEqual(budget.total(100), 50)
    }

    // MARK: the log

    private final class MemoryDaily: VoiceDailyStorage {
        var data: Data?
        func load() -> Data? { data }
        func save(_ newData: Data) { data = newData }
        func clear() { data = nil }
    }

    private func processWithMemoryCounters(_ fake: FakeServices) -> VoiceProcess {
        let process = VoiceProcess(services: fake, daily: VoiceDailyCounters(storage: MemoryDaily(), random: { 0 }))
        process.setOwnerPolicy(ownerOn: { true }, ownerTemplate: { nil })
        return process
    }

    func testPerCallLinesAreWrittenOnlyForAnAccountWithTheDiagnosticFlagAndDailyLinesAlways() throws {
        let process = processWithMemoryCounters(try services())
        var lines: [String] = []
        var diag = false
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { diag })
        process.emitCallLine("QA-VOICE v=1 ev=cstate call=0a1b2c3d st=lrn")
        XCTAssertTrue(lines.isEmpty, "no diagnostic flag: no per-call line")
        diag = true
        process.emitCallLine("QA-VOICE v=1 ev=cstate call=0a1b2c3d st=lrn")
        XCTAssertEqual(lines.count, 1)
        diag = false
        process.emitDailyLine("QA-VOICE v=1 ev=day calls=0")
        XCTAssertEqual(lines.count, 2, "the id-free daily counters do not depend on the flag")
    }

    func testTheLinesOfACallCarryNoContactAndTheCardFollowsTheStateAndEndsEmpty() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        var lines: [String] = []
        var displays: [VoiceCheckDisplay?] = []
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { true })
        process.setDisplayHandler { displays.append($0) }
        let session = try XCTUnwrap(process.beginCall(binding(contact: "alice-contact-id")))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(lines.contains { $0.hasPrefix("QA-VOICE v=1 ev=start call=11111111 ") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("QA-VOICE v=1 ev=end call=11111111 ") })
        for line in lines {
            XCTAssertTrue(line.hasPrefix("QA-VOICE v=1 ev="), line)
            XCTAssertFalse(line.lowercased().contains("alice"), "no contact id in a line: \(line)")
            XCTAssertFalse(line.contains("11111111-2222"), "only the first eight characters of the call id: \(line)")
        }
        XCTAssertFalse(displays.isEmpty)
        if case .some(.some(let first)) = displays.first {
            XCTAssertEqual(first, .learning, "a contact without a record is being learned")
        } else {
            XCTFail("the first state of the card is a state")
        }
        if case .some(.none) = displays.last {} else { XCTFail("nothing is shown after the call") }
    }

    func testTheDailyCountersOfACallAreWrittenWhenTheirDayIsOverAndDue() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding(contact: "alice-contact-id")))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        let now = Int(Date().timeIntervalSince1970)
        XCTAssertTrue(process.daily.dueLines(nowS: now, utcOffsetS: 0).isEmpty, "a day is written after it is over")
        let later = process.daily.dueLines(nowS: now + 3 * 86_400, utcOffsetS: 0)
        XCTAssertEqual(later.count, 5, "one day line and four strata")
        XCTAssertTrue(later[0].contains(" lrn=1 "), later[0])
        XCTAssertFalse(later.joined().lowercased().contains("alice"))
    }

    // MARK: the wipe, the deletion and the generation

    func testAWipeStopsEveryLiveSessionAndNothingOfThemIsWrittenAfterIt() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        XCTAssertTrue(process.hasLiveSession)
        XCTAssertTrue(process.wipeAll())
        session.queue.sync {}
        session.callEnded() // the call ends later: the engine is gone and nothing is written
        session.queue.sync {}
        XCTAssertEqual(fake.wipes, 1)
        XCTAssertTrue(fake.updates.isEmpty)
        XCTAssertEqual(fake.finished, 1)
        XCTAssertEqual(fake.released, 1, "the speech model session goes back")
        XCTAssertFalse(process.hasLiveSession)
    }

    func testAWipeThatFailsIsReportedAsAFailure() throws {
        let fake = try services()
        fake.wipeFails = true
        let process = processWithMemoryCounters(fake)
        XCTAssertFalse(process.wipeAll())
        XCTAssertEqual(fake.wipes, 1)
    }

    func testACallThatFinishesAfterAWipeOfAnotherPathWritesNothingBecauseTheGenerationMovedOn() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        try fake.wipeAll() // a wipe that did not go through the process: only the generation tells the call
        session.callEnded()
        session.queue.sync {}
        XCTAssertEqual(fake.staleUpdates, 1, "refused inside the lock of the store")
        XCTAssertTrue(fake.updates.isEmpty)
    }

    func testDeletingAContactDiscardsTheResultOfItsRunningCallAndDeletesItsRecord() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let session = try XCTUnwrap(process.beginCall(binding(contact: "Contact-1")))
        session.mediaStart()
        session.queue.sync {}
        let done = expectation(description: "deleted")
        var ok = false
        process.forgetContact("contact-1") { result in
            ok = result
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.deletes, ["contact-1"])
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(fake.updates.isEmpty, "the call with a deleted contact writes no record")
    }

    func testDeletingAContactWorksBeforeAnyCallOfTheProcess() throws {
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let done = expectation(description: "deleted")
        process.forgetContact("contact-7") { _ in done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(fake.deletes, ["contact-7"])
        XCTAssertEqual(fake.prepareCalls, 0, "no model is loaded for a deletion")
    }

    // MARK: hold

    func testOnlyAChangeOfTheHoldReachesTheEngine() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        session.holdChanged(false)
        session.holdChanged(true)
        session.holdChanged(true)
        session.holdChanged(false)
        session.queue.sync {}
        XCTAssertEqual(session.holdEventsFed, 2)
    }

    // MARK: the tier of the call

    private func tierInput(keyAgeS: Int = 90_000, device: Bool = true) -> VoiceTierInput {
        VoiceTierInput(
            pinState: .pinned, keyAgeS: keyAgeS, viaLegacyRow: !device, oobVerified: false, pinAnomaly: false, kcmacOk: true,
            heldUnresolved: false, authWord: .h)
    }

    func testACallIsTierZeroUntilATierMomentIsReportedAndTheLowestTierOfEveryMomentSticks() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 0, "no moment yet")
        session.reportTier(tierInput())
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 1)
        session.reportTier(tierInput(keyAgeS: 3_600))
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 0, "a young key at any moment")
        session.reportTier(tierInput())
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 0, "sticky: it never goes back up in the same call")
    }

    func testATierMomentBeforeTheEngineExistsDoesNotBuildIt() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.reportTier(tierInput())
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
    }

    func testTierMomentsThatComeBeforeTheEngineAreReplayedToItInOrderAndTheLowestSticks() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        // The host reports the protection of the call before the media start builds the engine.
        session.reportTier(tierInput(keyAgeS: 3_600))
        session.reportTier(tierInput(keyAgeS: 3_600)) // the same input again is not kept twice
        session.reportTier(tierInput())
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 0, "the young key of the first moment was not lost")
    }

    func testAnEarlyTierMomentThatIsTierOneGivesTierOneOnceTheEngineStarts() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.reportTier(tierInput())
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 1)
    }

    func testTierMomentsOfACheckThatGaveUpAreNotKept() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.account = nil // nobody is signed in: the check gives up at the media start
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        session.reportTier(tierInput())
        session.mediaStart()
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
        session.reportTier(tierInput(keyAgeS: 3_600))
        session.queue.sync {}
        XCTAssertNil(session.withEngine { $0 })
    }

    func testManyEarlyTierMomentsKeepTheLowestTierOfThemAll() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        // Far more moments than any buffer would hold, and the one with the young key comes late among them.
        for i in 0..<100 { session.reportTier(tierInput(keyAgeS: 90_000 + i)) }
        session.reportTier(tierInput(keyAgeS: 3_600))
        for i in 0..<100 { session.reportTier(tierInput(keyAgeS: 91_000 + i)) }
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 0, "the lowest tier of every moment, however many came first")
    }

    func testManyEarlyTierMomentsOfTierOneGiveTierOne() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (session, _) = makeSession(fake, process)
        for i in 0..<100 { session.reportTier(tierInput(keyAgeS: 90_000 + i)) }
        session.mediaStart()
        session.queue.sync {}
        XCTAssertEqual(session.withEngine { $0?.tier }, 1)
    }

    // MARK: the inputs of each tier moment (diagnostic line)

    func testTheTierLineNamesEveryInputWithWordsAndNumbersOnly() {
        var input = tierInput(keyAgeS: 3_600)
        XCTAssertEqual(VoiceCallSession.tierLine(call: "3113ad26", input: input),
                       "QA-VOICE v=1 ev=tierin call=3113ad26 t=0 pin=pinned age=young leg=0 oob=0 anom=0 kc=1 held=0 auth=h")
        input = tierInput(keyAgeS: -1, device: false)
        XCTAssertEqual(VoiceCallSession.tierLine(call: "3113ad26", input: input),
                       "QA-VOICE v=1 ev=tierin call=3113ad26 t=0 pin=pinned age=unk leg=1 oob=0 anom=0 kc=1 held=0 auth=h")
        XCTAssertTrue(VoiceCallSession.tierLine(call: "3113ad26", input: tierInput()).contains(" t=1 pin=pinned age=ok "))
        input = VoiceTierInput(pinState: .identityChanged, keyAgeS: 90_000, viaLegacyRow: false, oobVerified: true,
                               pinAnomaly: true, kcmacOk: false, heldUnresolved: true, authWord: .noWord)
        XCTAssertEqual(VoiceCallSession.tierLine(call: "3113ad26", input: input),
                       "QA-VOICE v=1 ev=tierin call=3113ad26 t=0 pin=identity_changed age=ok leg=0 oob=1 anom=1 kc=0 held=1 auth=none")
        input.authWord = .c
        XCTAssertTrue(VoiceCallSession.tierLine(call: "3113ad26", input: input).hasSuffix(" auth=c"))
    }

    func testEveryTierMomentWritesItsLineWhileDiagnosticLinesAreOnAndNoneWhenOff() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        var lines: [String] = []
        var diag = true
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { diag })
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.reportTier(tierInput(keyAgeS: 3_600)) // before the engine
        session.mediaStart()
        session.queue.sync {}
        session.reportTier(tierInput(keyAgeS: -1, device: false)) // after the engine
        session.reportTier(tierInput(keyAgeS: -1, device: false)) // the same input again still has its line
        session.queue.sync {}
        let tierLines = lines.filter { $0.contains("ev=tierin") }
        XCTAssertEqual(tierLines.count, 3)
        XCTAssertEqual(tierLines.first,
                       "QA-VOICE v=1 ev=tierin call=11111111 t=0 pin=pinned age=young leg=0 oob=0 anom=0 kc=1 held=0 auth=h")
        XCTAssertTrue(tierLines[1].contains("age=unk leg=1"))
        diag = false
        session.reportTier(tierInput())
        session.queue.sync {}
        XCTAssertEqual(lines.filter { $0.contains("ev=tierin") }.count, 3, "no flag: no line")
    }

    // MARK: the store of the end of a call

    func testAWriteThatFailsAtTheEndOfACallWritesAStoreFailLine() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        fake.updateError = VoiceStoreError(.io, "disk")
        let process = processWithMemoryCounters(fake)
        var lines: [String] = []
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { true })
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(lines.contains("QA-VOICE v=1 ev=store call=11111111 op=write res=fail why=-"), lines.joined(separator: "\n"))
    }

    func testAWriteRefusedBecauseTheCallIsStaleIsNotAFailure() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        var lines: [String] = []
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { true })
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        fake.account = "acct-2"
        session.callEnded()
        session.queue.sync {}
        XCTAssertTrue(lines.contains("QA-VOICE v=1 ev=store call=11111111 op=write res=stale why=-"))
        XCTAssertFalse(lines.contains { $0.contains("res=fail") })
    }

    func testAWriteThatWorksWritesNoStoreLine() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        var lines: [String] = []
        process.setLogging(sink: { lines.append($0) }, diagLinesEnabled: { true })
        let session = try XCTUnwrap(process.beginCall(binding()))
        session.mediaStart()
        session.queue.sync {}
        session.callEnded()
        session.queue.sync {}
        XCTAssertFalse(lines.contains { $0.contains("ev=store") && $0.contains("op=write") })
    }

    func testTheEngineOfEachCallGetsTheDeviceOfThatCallAndANextCallWithoutOneGetsNone() throws {
        VoiceFeature.setProvider { true }
        let fake = try services()
        let process = processWithMemoryCounters(fake)
        let (first, _) = makeSession(fake, process, binding: binding(device: "dev-1"))
        first.mediaStart()
        first.queue.sync {}
        let (second, _) = makeSession(fake, process, binding: binding(device: nil))
        second.mediaStart()
        second.queue.sync {}
        XCTAssertEqual(fake.tagDevices, ["dev-1"], "the second call is bound to no device, not to the one of the call before, and has no tag")
        XCTAssertNil(second.binding.peerDeviceId)
    }

    // MARK: the card

    func testEachStateOfTheMachineHasItsOwnStateOfTheCard() {
        XCTAssertEqual(VoiceCheckDisplay(shown: .matches, detail: nil), .matches)
        XCTAssertEqual(VoiceCheckDisplay(shown: .checking, detail: nil), .checking)
        XCTAssertEqual(VoiceCheckDisplay(shown: .checking, detail: .differentSetup), .checkingDifferentSetup)
        XCTAssertEqual(VoiceCheckDisplay(shown: .differs, detail: nil), .differs)
        XCTAssertEqual(VoiceCheckDisplay(shown: .differs, detail: .deviceNew), .differsNewDevice)
        XCTAssertEqual(VoiceCheckDisplay(shown: .off, detail: nil), .off)
        XCTAssertEqual(VoiceCheckDisplay(shown: .cannotVerify, detail: .audio), .cannotVerify)
        XCTAssertEqual(VoiceCheckDisplay(shown: .learning, detail: nil), .learning)
        XCTAssertEqual(VoiceCheckDisplay(shown: .changed, detail: nil), .changed)
    }

    /// The speaker session is OPENED only with the phone unlocked; an open one runs when the phone is locked.
    func testTheWindowEmbedderRunsAnOpenSessionWhileLockedButNeverOpensOneThen() throws {
        let text = try VoiceTierInputsTests.source("QAudionEngine/Sources/QAudionEngine/Voice/VoiceModels.swift")
        XCTAssertTrue(text.contains("guard protectedData.isAvailable || sessionIsOpen() else { return nil }"))
        XCTAssertTrue(text.contains("sessionIsOpen: @escaping () -> Bool = { SpeakerModel.shared.isLoaded }"))
    }
}
