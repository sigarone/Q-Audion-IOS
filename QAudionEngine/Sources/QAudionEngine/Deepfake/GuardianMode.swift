import Foundation

/// Whether the check of the received speech is inert for a call: no model session, no window, nothing published.
///
/// While no model is validated (`GuardianMode.validatedModelSha256` empty) the check only observes, and an observed
/// score goes nowhere but the log of the accounts that have the diagnostic lines on. So for every other account a call
/// loads no model at all (the model costs 330 to 660 ms per 15 s window on an iPhone and about 120 MB of resident memory).
/// An account with the diagnostic lines (`VoiceProcess.diagLinesOn`, the flag `voice.diag_lines`, the one switch the
/// per-call voice lines already use) keeps the observation. The remote flag `guardian.force_inert` (public flags file,
/// default off) makes the check inert for every account: the A/B and kill switch, same name on Android. Once a model is
/// validated the check is not inert for anyone, unless that flag says so. Decided once per call, at its start.
public enum GuardianInertPolicy {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var forceInertProvider: @Sendable () -> Bool = { false }

    /// Reads `guardian.force_inert` from the app's feature flags; set once at app start (the engine cannot import the
    /// flags). Unset reads as off. The closure may be called from any queue.
    public static func setForceInertProvider(_ provider: @escaping @Sendable () -> Bool) {
        lock.lock()
        forceInertProvider = provider
        lock.unlock()
    }

    /// The rule. `diagLinesOn` is asked only when it can matter (no force, nothing validated).
    static func isInert(validated: Set<String>, forceInert: Bool, diagLinesOn: @autoclosure () -> Bool) -> Bool {
        if forceInert { return true }
        if !validated.isEmpty { return false }
        return !diagLinesOn()
    }

    /// The decision for the call that starts now, from the live flags.
    static func currentlyInert(validated: Set<String>) -> Bool {
        lock.lock()
        let provider = forceInertProvider
        lock.unlock()
        return isInert(validated: validated, forceInert: provider(), diagLinesOn: VoiceProcess.shared.diagLinesOn)
    }
}

/// The check of the received speech: one model run per window, feeding the in-call confidence value and the
/// sustained-low alarm.
///
/// Flow. Every decoded chunk goes to `GuardianWindowAccumulator`, which drops silent chunks and hands out
/// back-to-back windows of `windowSamples` (4.04 s of non-silent audio, no overlap, no sample scored twice). Each
/// window is offered to one inference job at a time on a low-priority queue:
/// 1. the speech gate: a window with less than `minSpeechMs` of speech is not scored and changes nothing;
/// 2. one model run, which yields two readings of the same window (`WindowScore`).
///
/// What a scored window does:
/// - `alarm` goes into `ConfidenceIndex` (a moving average over the scored windows). When its level has been red
///   for `sustainedRedWindows` scored windows in a row, `onAlert` fires, then not again for `alertCooldownMs`.
///   A window that is not red ends the run of red windows.
/// - `genuine`, calibrated (`guardianIndex`), is delivered through `onScoreUpdated` and `onScoreBreakdown`.
///
/// Cadence. One run per 4.04 s of received speech. With the moving average at 0.1 per window, a stream that reads
/// 0 from a settled genuine level (1.0) turns red at the 14th window and fires at the 15th: 60.6 s of received
/// speech. From the level a call starts at (0.5) it fires at the 8th window: 32.3 s.
///
/// Windows that are not scored. A window is dropped, unscored, when a run is still in flight, when the CPU
/// governor holds it back (background load, or thermal pressure in the foreground, see `BackgroundCpuGovernor`),
/// or while the duty gate rests after a slow run (`InferenceDutyGate`). None of these changes the moving average,
/// the run of red windows or the cooldown. In the foreground the governor stops its thermal thinning while this
/// check reports a result below green, so a stream that reads low is scored at every window again; in the
/// background the governor follows the CPU load only.
///
/// Forced runs. A stream whose windows all stay under the speech gate would never be scored. So the speech of the
/// gated windows is added up, and the window that brings the sum to a whole window (`forcedSpeechMs`), or is the
/// `forcedAfterGatedWindows`-th gated window in a row with some speech in it, is scored although the gate would
/// hold it. A window with no speech at all is never forced and does not count. A forced run goes through the same
/// in-flight rule, governor and duty gate as any run. Its window holds little speech, and such a window tends to
/// read genuine, so a forced reading that is better than what the check already holds is no new evidence
/// (`forcedCounts`): when its alarm reading is above the alarm's moving average and its confidence value is above
/// the moving average of the relayed values, nothing happens: nothing is relayed, and the moving averages, the
/// run of red windows and the suspicious flag stay as they were. A forced reading that is lower than or equal to
/// either average counts exactly like any other reading, so a stream that keeps reading the same low value is
/// followed down to the alarm. Ordinary readings are not affected, so a genuine caller recovers through them as
/// before.
public final class GuardianMode: @unchecked Sendable {
    /// Fires on the inference queue when the alarm level has stayed red (see the type's description).
    public var onAlert: ((ConfidenceIndex.Level, Float) -> Void)?
    /// The calibrated genuine reading of each scored window, on the inference queue.
    public var onScoreUpdated: ((Float) -> Void)?
    /// The raw genuine reading and its calibrated value for each scored window, on the inference queue.
    public var onScoreBreakdown: ((_ genuine: Float, _ combined: Float) -> Void)?

    /// The two readings of one model run over one window, both in [0, 1] (1 = genuine).
    struct WindowScore: Equatable, Sendable {
        let alarm: Float
        let genuine: Float
    }

    enum WindowResult: Equatable, Sendable {
        case scored(WindowScore)
        /// The speech gate found too little speech (`speechMs` of it): the window is not scored.
        case noSpeech(speechMs: Int)
        /// No model, or the run failed.
        case failed
    }

    /// What scores a window: 48 kHz mono samples in [-1, 1). With `force` the speech gate is not asked and the
    /// window is scored (the result is then never `.noSpeech`).
    typealias WindowScorer = @Sendable (_ window: [Float], _ force: Bool) -> WindowResult
    /// A scorer with one reading, used for both (nil = no reading).
    typealias Scorer = @Sendable ([Float]) -> Float?
    /// Runs the job that scores a window. Production: a serial low-priority queue.
    typealias Executor = @Sendable (@escaping @Sendable () -> Void) -> Void

    struct Tier1Stats: Equatable {
        var windowsReady = 0
        /// Windows the speech gate did not let through.
        var windowsSkipped = 0
        /// Windows dropped because a run was in flight or the duty gate was resting.
        var windowsDropped = 0
        /// Windows the CPU governor held back.
        var windowsHeld = 0
        var inferences = 0
        /// Runs that were forced on a window the speech gate would have held (they are in `inferences` too), and
        /// how many of them were no new evidence and changed nothing.
        var forcedRuns = 0
        var forcedIgnored = 0
        var nilScores = 0
        var inferenceInFlight = false
        var pendingSamples = 0
    }

    /// Speech a window must hold to be scored.
    static let minSpeechMs = 1_500
    /// Scored windows in a row at the red level before the alarm.
    static let sustainedRedWindows = 2
    /// Speech of gated windows that forces a run: one whole window of it.
    static let forcedSpeechMs = GuardianWindowAccumulator.defaultWindowSamples / 48
    /// Gated windows in a row, each with some speech, that force a run.
    static let forcedAfterGatedWindows = 3

    /// SHA-256 of the synthetic-speech models whose score was validated on the audio chain of a call (the codec the calls use).
    /// A model that is not in this set is OBSERVED: its score is computed and logged, and drives neither the alert, nor the
    /// confidence badge, nor the re-key period, nor the thermal thinning. Empty until a model is validated.
    public static let validatedModelSha256: Set<String> = []

    /// Whether the score of the model with this hash may drive anything. `provider` nil is a check built without a model gate
    /// (tests, injected scorers): it always enforces.
    static func isObserving(sha: String?, gated: Bool, validated: Set<String>) -> Bool {
        guard gated else { return false }
        guard let sha else { return true }
        return !validated.contains(sha.lowercased())
    }

    /// `[Guardian] observe=1 id=ab12cd34` (`observe=0` when enforcing): the mode and the first eight characters of the model
    /// hash. The words are the ones that the phone-log shipper passes verbatim: it masks a `mode=<word>` value and every
    /// `model=` key (a device-model key), so `mode=observe model=...` would not reach the log.
    static func modeLine(observing: Bool, sha: String?) -> String {
        "[Guardian] observe=\(observing ? 1 : 0) id=\(sha.map { String($0.prefix(8)) } ?? "none")"
    }

    /// `[Guardian] inert=1` (`inert=0` when the check runs): one line per call, written at its start.
    static func inertLine(inert: Bool) -> String { "[Guardian] inert=\(inert ? 1 : 0)" }

    /// `[Guardian] observe=1 alarm=97 idx=98`: what an observed model would have given, in percent.
    static func observedLine(alarm: Float, index: Float) -> String {
        "[Guardian] observe=1 alarm=\(Int((min(1, max(0, alarm)) * 100).rounded())) idx=\(Int((min(1, max(0, index)) * 100).rounded()))"
    }

    /// Whether the score of the model that is loaded now drives nothing (not validated). True while no model is loaded.
    public var isObserving: Bool {
        lock.lock()
        let inert = inertCall
        lock.unlock()
        return inert || Self.isObserving(sha: modelSha?(), gated: modelSha != nil, validated: validatedModels)
    }

    /// True for the current call when the check was started inert (see `GuardianInertPolicy`): it loaded no model and
    /// takes no window.
    public var isInert: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inertCall
    }

    /// The observed values go to the log only where the diagnostic lines of the account are on. (Outside `runInference`, whose
    /// scored window takes no input of the voice check.)
    static func printObserved(alarm: Float, index: Float) {
        guard VoiceProcess.shared.diagLinesOn else { return }
        print(observedLine(alarm: alarm, index: index))
    }

    private let modelSha: (@Sendable () -> String?)?
    private let validatedModels: Set<String>
    /// The moving average of an observed model, kept apart so that the shared one (the wave of the call screen) is not fed by it.
    private let shadow = ConfidenceIndex()
    private var modeLogged = false
    /// Decides at each `beginCall` whether the call is inert. nil (tests, injected scorers) = never.
    private let inertPolicy: (@Sendable () -> Bool)?
    /// The call that is up now was started inert (guarded by `lock`).
    private var inertCall = false

    private let windowScorer: WindowScorer
    private let scorerAvailable: Bool
    private let scorerStillUsable: @Sendable () -> Bool
    private let warmUpScorer: (@Sendable () -> Void)?
    private let releaseScorer: (@Sendable () -> Void)?
    private let executor: Executor
    private let governor: BackgroundCpuGovernor?
    private let nowMs: @Sendable () -> Int64
    private let uptimeNs: @Sendable () -> UInt64
    private let meter: CallWorkMeter?
    private let confidence = ConfidenceIndex()
    private let lock = NSLock()
    private var enabled = true
    private var accumulator: GuardianWindowAccumulator
    private var stats = Tier1Stats()
    private var dutyGate = InferenceDutyGate()
    /// Bumped by `beginCall` and `endCall`: a run that started before is discarded when it ends.
    private var epoch = 0

    private let windowSamples: Int
    private var redWindows = 0
    /// Speech (ms) of the gated windows since the last run, and how many of them in a row held some speech.
    private var gatedSpeechMs = 0
    private var gatedWindowsWithSpeech = 0
    /// The moving average of the relayed confidence values, as the receiver of `onScoreBreakdown` keeps it
    /// (`GuardianDisplayConfidence`): what a forced reading is compared with.
    private var relayedAverage: Float = GuardianDisplayConfidence.noReading
    private let alertCooldownMs: Int64 = 30000
    private var lastAlertMs: Int64?

    /// The production check: the shared model, the shared speech detector, a serial low-priority queue.
    public convenience init() {
        let analyzer = VoiceprintAnalyzer.shared
        let queue = DispatchQueue(label: "qaudion.guardian.tier1", qos: .utility)
        let meter = CallWorkMeter.shared
        self.init(
            windowScorer: { window, force in
                let input = VoiceprintAnalyzer.modelInput(window48k: window)
                if !force {
                    let speech = meter.measure(.speechGate, countCpu: false) {
                        SileroWindowSpeechDetector.shared.speechMsIfAvailable(pcm16k: input)
                    }
                    // No detector is not "no speech": the window is scored.
                    if let speech, speech < GuardianMode.minSpeechMs { return .noSpeech(speechMs: max(0, speech)) }
                }
                guard let pair = analyzer.scorePair(input16k: input) else { return .failed }
                return .scored(pair)
            },
            scorerAvailable: VoiceprintAnalyzer.runtimeAvailable,
            scorerStillUsable: { analyzer.canScore },
            warmUpScorer: { analyzer.warmUp() },
            releaseScorer: { analyzer.release() },
            executor: { job in queue.async { job() } },
            nowMs: { Int64(Date().timeIntervalSince1970 * 1000) },
            governor: BackgroundCpuGovernor(flag: .shared),
            meter: meter,
            modelSha: { analyzer.modelSha256 },
            inertPolicy: { GuardianInertPolicy.currentlyInert(validated: GuardianMode.validatedModelSha256) }
        )
    }

    /// A check whose scorer gives one reading per window, used as both readings.
    convenience init(
        scorer: @escaping Scorer,
        scorerAvailable: Bool = true,
        scorerStillUsable: @escaping @Sendable () -> Bool = { true },
        warmUpScorer: (@Sendable () -> Void)? = nil,
        releaseScorer: (@Sendable () -> Void)? = nil,
        executor: @escaping Executor,
        nowMs: @escaping @Sendable () -> Int64,
        uptimeNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        windowSamples: Int = GuardianWindowAccumulator.defaultWindowSamples,
        governor: BackgroundCpuGovernor? = nil
    ) {
        self.init(
            windowScorer: { window, _ in
                guard let value = scorer(window) else { return .failed }
                return .scored(WindowScore(alarm: value, genuine: value))
            },
            scorerAvailable: scorerAvailable,
            scorerStillUsable: scorerStillUsable,
            warmUpScorer: warmUpScorer,
            releaseScorer: releaseScorer,
            executor: executor,
            nowMs: nowMs,
            uptimeNs: uptimeNs,
            windowSamples: windowSamples,
            governor: governor
        )
    }

    init(
        windowScorer: @escaping WindowScorer,
        scorerAvailable: Bool = true,
        scorerStillUsable: @escaping @Sendable () -> Bool = { true },
        warmUpScorer: (@Sendable () -> Void)? = nil,
        releaseScorer: (@Sendable () -> Void)? = nil,
        executor: @escaping Executor,
        nowMs: @escaping @Sendable () -> Int64,
        uptimeNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        windowSamples: Int = GuardianWindowAccumulator.defaultWindowSamples,
        governor: BackgroundCpuGovernor? = nil,
        meter: CallWorkMeter? = nil,
        modelSha: (@Sendable () -> String?)? = nil,
        validatedModels: Set<String> = GuardianMode.validatedModelSha256,
        inertPolicy: (@Sendable () -> Bool)? = nil
    ) {
        self.inertPolicy = inertPolicy
        self.modelSha = modelSha
        self.validatedModels = validatedModels
        self.windowScorer = windowScorer
        self.scorerAvailable = scorerAvailable
        self.scorerStillUsable = scorerStillUsable
        self.warmUpScorer = warmUpScorer
        self.releaseScorer = releaseScorer
        self.executor = executor
        self.governor = governor
        self.nowMs = nowMs
        self.uptimeNs = uptimeNs
        self.meter = meter
        self.windowSamples = windowSamples
        self.accumulator = GuardianWindowAccumulator(windowSamples: windowSamples)
    }

    /// Takes one decoded chunk (little-endian Int16 mono, 48 kHz, any length). Costs one pass for the silence gate
    /// and one copy into the window; the model run happens on the inference queue.
    public func processFrame(_ pcmFrame: Data) {
        // No runtime, or a model that failed to load: no per-chunk work at all.
        guard scorerAvailable, scorerStillUsable() else { return }
        lock.lock()
        // An inert call takes no audio at all: nothing accumulates, no window is built, no model is touched.
        guard enabled, !inertCall else { lock.unlock(); return }
        let windows = accumulator.append(int16LE: pcmFrame)
        stats.pendingSamples = accumulator.pendingSamples
        var candidate: [Float]?
        for window in windows {
            stats.windowsReady += 1
            // Only a chunk longer than a whole window can complete two: the newest is offered, the rest dropped.
            if candidate != nil { stats.windowsDropped += 1 }
            candidate = window
        }
        guard let newest = candidate else { lock.unlock(); return }
        guard !stats.inferenceInFlight, dutyGate.allows(nowNs: uptimeNs()) else {
            stats.windowsDropped += 1
            lock.unlock()
            return
        }
        // The CPU governor is asked only when a window is about to be scored. A window it holds back is not
        // scored and changes nothing else.
        var summaryToLog: BackgroundCpuGovernor.Summary?
        if let governor {
            let decision = governor.decide()
            summaryToLog = decision.summary
            if !decision.run {
                stats.windowsHeld += 1
                lock.unlock()
                if let summaryToLog { print(summaryToLog.logLine(label: "Guardian")) }
                return
            }
        }
        stats.inferenceInFlight = true
        let mine = epoch
        lock.unlock()
        if let summaryToLog { print(summaryToLog.logLine(label: "Guardian")) }

        executor { [weak self] in self?.runInference(on: newest, epoch: mine) }
    }

    /// Loads the model ahead of the first window, on the inference queue. Does nothing where there is no runtime.
    public func warmUp() {
        guard scorerAvailable, let warm = warmUpScorer else { return }
        executor { warm() }
    }

    /// A call starts: the audio still waiting for a window, the moving average, the run of red windows and the
    /// cooldown start clean, and the model is loaded ahead of the first window.
    public func beginCall() {
        resetStream()
        // Decided here, once, outside the lock (the diagnostic-lines flag lives on the main thread).
        let inert = inertPolicy?() ?? false
        lock.lock()
        inertCall = inert
        lock.unlock()
        // The one line of the call that says which of the two it is (written for every account: a word and a number).
        if inertPolicy != nil { print(Self.inertLine(inert: inert)) }
        if !inert { warmUp() }
    }

    /// The call is over: nothing of its audio is kept, the thinning is no longer suspended on this check's account,
    /// and the model leaves memory (after a run that may still be in flight).
    public func endCall() {
        lock.lock()
        let wasInert = inertCall
        inertCall = false
        lock.unlock()
        resetStream()
        governor?.pressure.setSuspicious(false, source: "guardian")
        // An inert call never loaded a model: nothing to give back.
        if !wasInert, let release = releaseScorer { executor { release() } }
    }

    private func resetStream() {
        lock.lock()
        epoch += 1
        accumulator = GuardianWindowAccumulator(windowSamples: windowSamples)
        stats.pendingSamples = 0
        redWindows = 0
        gatedSpeechMs = 0
        gatedWindowsWithSpeech = 0
        relayedAverage = GuardianDisplayConfidence.noReading
        lastAlertMs = nil
        dutyGate = InferenceDutyGate()
        // Inside the lock: a run of the call that just ended checks the epoch under the same lock before it
        // touches the moving average.
        confidence.reset()
        shadow.reset()
        modeLogged = false
        lock.unlock()
    }

    /// The calibrated genuine reading used by `guardianIndex`, clamped to [0, 1].
    private static func calibratedGenuine(_ raw: Float) -> Float {
        VoiceprintAnalyzer.calibrate(min(1, max(0, raw)))
    }
    private static let indexWeightGenuine: Float = 0.4
    private static let indexConstant: Float = 0.3

    private func runInference(on window: [Float], epoch mine: Int) {
        let startedNs = uptimeNs()
        let cpuStartedNs = CallWorkMeter.threadCpuNs()
        // The run counts in the process-wide budget of the contact-voice check (nothing while that is off).
        var forced = false
        let result: WindowResult = VoiceBusy.measure("guardian") { () -> WindowResult in
            let first = windowScorer(window, false)
            guard case .noSpeech(let speechMs) = first, noteGatedWindow(speechMs: speechMs, epoch: mine) else {
                return first
            }
            // The gate held this window, and the gated speech has reached the point where a run is due.
            forced = true
            return windowScorer(window, true)
        }
        let endedNs = uptimeNs()
        let elapsedNs = endedNs &- startedNs
        let elapsedMs = Int(elapsedNs / 1_000_000)
        meter?.addBusy(.speechCheck, ns: elapsedNs)
        let cpuEndedNs = CallWorkMeter.threadCpuNs()
        if cpuEndedNs > cpuStartedNs { meter?.addModelCpu(ns: cpuEndedNs - cpuStartedNs) }

        let sha = modelSha?()
        let observing = Self.isObserving(sha: sha, gated: modelSha != nil, validated: validatedModels)
        lock.lock()
        stats.inferenceInFlight = false
        dutyGate.finished(nowNs: endedNs, tookNs: elapsedNs)
        guard epoch == mine else {
            // The call this window belonged to is over: its result touches nothing, not the moving average and
            // not the suspicious flag, which belong to the call that is up now.
            lock.unlock()
            return
        }
        let score: WindowScore
        switch result {
        case .scored(let value):
            score = value
        case .noSpeech:
            stats.windowsSkipped += 1
            lock.unlock()
            return
        case .failed:
            // No reading is not a reading: the moving average is left as it was.
            stats.nilScores += 1
            let s = stats
            lock.unlock()
            if Self.isLogged(s.nilScores) { print(Self.diagnosticLine(s, ms: elapsedMs)) }
            return
        }
        // A run happened: the count of gated speech starts again.
        gatedSpeechMs = 0
        gatedWindowsWithSpeech = 0
        stats.inferences += 1
        if forced { stats.forcedRuns += 1 }

        let combined = Self.guardianIndex(deepfake: score.genuine)
        if forced, !Self.forcedCounts(
            alarm: score.alarm, combined: combined,
            alarmAverage: (observing ? shadow : confidence).currentScore, relayedAverage: relayedAverage) {
            // No new evidence: nothing is relayed and nothing changes.
            stats.forcedIgnored += 1
            let s = stats
            lock.unlock()
            if Self.isLogged(s.inferences) { print(Self.diagnosticLine(s, ms: elapsedMs)) }
            return
        }
        let level = (observing ? shadow : confidence).update(score.alarm)
        relayedAverage = GuardianDisplayConfidence.next(ema: relayedAverage, combined: combined)
        // A result below green on either reading suspends the thermal thinning of every check (never for an observed model).
        let suspicious = !observing && (level != .green || combined < ConfidenceIndex.greenThreshold)

        var fire = false
        if observing {
            redWindows = 0
        } else if level == .red {
            redWindows += 1
            let now = nowMs()
            if redWindows >= Self.sustainedRedWindows,
               lastAlertMs.map({ now - $0 >= alertCooldownMs }) ?? true {
                lastAlertMs = now
                fire = true
            }
        } else {
            redWindows = 0
        }
        let alert = fire ? onAlert : nil
        let s = stats
        let firstOfCall = !modeLogged
        modeLogged = true
        lock.unlock()

        governor?.pressure.setSuspicious(suspicious, source: "guardian")
        // Measured cost of a run, throttled (first, then every 10th).
        if Self.isLogged(s.inferences) { print(Self.diagnosticLine(s, ms: elapsedMs)) }
        if firstOfCall || Self.isLogged(s.inferences) { print(Self.modeLine(observing: observing, sha: sha)) }
        if observing {
            // Computed and logged, and nothing else: no alert, no badge, no re-key period (the behaviour before the score existed).
            // The per-window values are voice data: only where the diagnostic lines of the account are on.
            if Self.isLogged(s.inferences) { Self.printObserved(alarm: score.alarm, index: combined) }
            return
        }
        onScoreUpdated?(combined)
        onScoreBreakdown?(score.genuine, combined)
        alert?(.red, score.alarm)
    }

    /// Whether a forced reading is new evidence. It is not only when it is better than what the check holds on
    /// both readings: its alarm reading above the alarm's moving average and its confidence value above the moving
    /// average of the relayed values. Lower or equal on either counts, and so does the first reading of a call
    /// (nothing was relayed yet, so there is nothing to compare it with).
    static func forcedCounts(alarm: Float, combined: Float, alarmAverage: Float, relayedAverage: Float) -> Bool {
        if relayedAverage < 0 || !relayedAverage.isFinite { return true }
        return alarm <= alarmAverage || combined <= relayedAverage
    }

    /// Counts a window the speech gate held and says whether a run is now due on it. A window with no speech
    /// changes nothing. False for a window of a call that is over.
    private func noteGatedWindow(speechMs: Int, epoch mine: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == mine, speechMs > 0 else { return false }
        gatedSpeechMs += speechMs
        gatedWindowsWithSpeech += 1
        return gatedSpeechMs >= Self.forcedSpeechMs || gatedWindowsWithSpeech >= Self.forcedAfterGatedWindows
    }

    /// The confidence value of one window: c = (0.4 df' + 0.3) / 0.7, df' the calibrated genuine reading (below
    /// `genuineFloor` the reading is left as it is, at or above it it is mapped onto `[displayFloor, 1]`). The constant
    /// term keeps the operating points of the former two-term index, whose second term was saturated on every scored
    /// window, so the levels, alerts and re-key periods keep their meaning on both platforms.
    static func guardianIndex(deepfake: Float) -> Float {
        let df = calibratedGenuine(deepfake)
        return min(1, max(0, (indexWeightGenuine * df + indexConstant) / (indexWeightGenuine + indexConstant)))
    }

    /// "[Guardian] count=10 ms=412 windows=19 skipped=9 dropped=0 nil=0": the cost of the last run and the counts
    /// since the check was built. Short words and numbers only, which the phone-log shipper passes verbatim
    /// (`scripts/test_ship_ios_guardian_vocab.py`).
    static func diagnosticLine(_ s: Tier1Stats, ms: Int) -> String {
        "[Guardian] count=\(s.inferences) ms=\(ms) windows=\(s.windowsReady) skipped=\(s.windowsSkipped)"
            + " dropped=\(s.windowsDropped) nil=\(s.nilScores)"
    }

    static func isLogged(_ count: Int) -> Bool { count == 1 || (count > 0 && count % 10 == 0) }

    public func setEnabled(_ enabled: Bool) {
        lock.lock(); self.enabled = enabled; lock.unlock()
        if !enabled { governor?.pressure.setSuspicious(false, source: "guardian") }
    }
    public func getConfidenceIndex() -> ConfidenceIndex { confidence }
    public var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return enabled }

    var tier1Stats: Tier1Stats { lock.lock(); defer { lock.unlock() }; return stats }
}

/// Bounds the share of time one model stream may spend running. After a run that took `t`, the next run may start
/// only `restFactor * t` later (at most `maxRestNs`), so the stream stays at or below `1 / (1 + restFactor)` of one
/// thread's wall time however slow a run becomes. A run of ordinary length rests for less than the distance between
/// two windows and is never affected. Pure value type on the caller's monotonic clock.
struct InferenceDutyGate: Equatable {
    static let restFactor: UInt64 = 3
    /// The longest rest: the largest gap the thermal governor allows between two runs of a check.
    static let maxRestNs: UInt64 = UInt64(ThermalGrade.maxGapSeconds * 1_000_000_000)

    private var notBeforeNs: UInt64?

    mutating func finished(nowNs: UInt64, tookNs: UInt64) {
        let rest = tookNs > Self.maxRestNs / Self.restFactor ? Self.maxRestNs : tookNs * Self.restFactor
        notBeforeNs = nowNs &+ rest
    }

    func allows(nowNs: UInt64) -> Bool {
        guard let limit = notBeforeNs else { return true }
        // A clock that went back by more than the longest rest is not trusted: the stream runs.
        if limit > nowNs, limit - nowNs > Self.maxRestNs { return true }
        return nowNs >= limit
    }
}
