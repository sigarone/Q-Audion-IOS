import Foundation

/// Scores one window of received speech with the synthetic-speech model.
///
/// Per window: 48 kHz mono in [-1, 1) is reduced to 16 kHz (average of three samples), padded or cut to the model's
/// input length, run once, and both readings of that one run are returned (`GuardianMode.WindowScore`):
/// - `alarm`: the logistic of the genuine-class output, calibrated. The sustained-low alarm follows it.
/// - `genuine`: the two-class probability of the genuine class. The in-call confidence value follows it.
///
/// The model has one owner in the process (`shared`): it is loaded at the first `warmUp()` or the first score,
/// exactly once, under `loadLock` (a concurrent caller waits for that load instead of starting another), and
/// `release()` drops it so that nothing stays in memory between calls. After a release the next use loads again.
/// A load that failed is not retried until a release.
public final class VoiceprintAnalyzer: @unchecked Sendable {
    /// The analyzer every call uses: one model session for the process.
    public static let shared = VoiceprintAnalyzer()

    private let modelManager: ModelManager
    private let loadModel: () -> Bool
    private let unloadModel: () -> Void

    /// Serialises the load and the release. Held for the whole load, so nothing latency-sensitive may take it: the
    /// per-chunk check (`canScore`) reads `stateLock` instead.
    private let loadLock = NSLock()
    private var loadAttempted = false
    /// Guards the two flags below only; never held across a load.
    private let stateLock = NSLock()
    private var loadSucceeded = false
    private var loadFailed = false

    static let downsampleFactor = 48_000 / ModelManager.modelSampleRate // 3

    /// Calibration of a raw reading: below `genuineFloor` it is left as it is (a low reading is never raised), at or
    /// above it the reading is mapped linearly onto `[displayFloor, 1]`.
    private static let genuineFloor: Float = 0.20
    private static let displayFloor: Float = 0.95

    public convenience init() {
        let manager = ModelManager()
        self.init(modelManager: manager, loadModel: { manager.loadModel() }, unloadModel: { manager.unloadModel() })
    }

    init(modelManager: ModelManager, loadModel: @escaping () -> Bool, unloadModel: @escaping () -> Void = {}) {
        self.modelManager = modelManager
        self.loadModel = loadModel
        self.unloadModel = unloadModel
    }

    /// False where the runtime does not exist (the simulator): the caller then does no per-chunk work at all.
    public static var runtimeAvailable: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    public var isModelLoaded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return loadSucceeded
    }

    /// SHA-256 of the model that is loaded (nil when none is).
    public var modelSha256: String? { modelManager.activeModelSha256 }

    /// False only after a load that failed. True before any load, so the first window can trigger it.
    public var canScore: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return !loadFailed
    }

    /// Loads the model if it is not loaded. Safe to repeat and to race with a score.
    public func warmUp() {
        _ = ensureLoaded()
    }

    /// Drops the model. The next `warmUp()` or score loads it again.
    public func release() {
        loadLock.lock()
        defer { loadLock.unlock() }
        guard loadAttempted else { return }
        unloadModel()
        loadAttempted = false
        stateLock.lock()
        loadSucceeded = false
        loadFailed = false
        stateLock.unlock()
    }

    private func ensureLoaded() -> Bool {
        loadLock.lock()
        defer { loadLock.unlock() }
        if !loadAttempted {
            loadAttempted = true
            let ok = loadModel()
            stateLock.lock()
            loadSucceeded = ok
            loadFailed = !ok
            stateLock.unlock()
            return ok
        }
        return isModelLoaded
    }

    /// The model's input for a 48 kHz window: one output sample per three input samples (their average), zero padded
    /// or cut to the input length.
    static func modelInput(window48k: [Float]) -> [Float] {
        let factor = downsampleFactor
        let inputLength = ModelManager.modelInputLength
        var input = [Float](repeating: 0, count: inputLength)
        let available = min(window48k.count / factor, inputLength)
        let scale = 1 / Float(factor)
        for i in 0..<available {
            let offset = i * factor
            var sum: Float = 0
            for j in 0..<factor { sum += window48k[offset + j] }
            input[i] = sum * scale
        }
        return input
    }

    /// The alarm reading of one 48 kHz window, or nil when there is no model or the run failed.
    public func score(window48k: [Float]) -> Float? {
        guard ensureLoaded() else { return nil }
        return scoreLoaded(input16k: Self.modelInput(window48k: window48k))?.alarm
    }

    /// Both readings of one window already at the model's rate and length (see `modelInput`), or nil when there is
    /// no model or the run failed.
    func scorePair(input16k: [Float]) -> GuardianMode.WindowScore? {
        guard ensureLoaded() else { return nil }
        return scoreLoaded(input16k: input16k)
    }

    private func scoreLoaded(input16k: [Float]) -> GuardianMode.WindowScore? {
        // The hash is read BEFORE the run: a release at the end of a call must not turn this window's read into a logit.
        let isProbability = ModelManager.outputIsProbability(sha: modelManager.activeModelSha256)
        do {
            let logits = try modelManager.runLogits(waveform: input16k)
            if isProbability {
                return Self.windowScore(probabilityOfGenuine: logits.bonafide)
            }
            return Self.windowScore(bonafide: logits.bonafide, spoof: logits.spoof)
        } catch {
            return nil
        }
    }

    /// The readings of a model whose output is already P(genuine) (label 1 = genuine, higher = more genuine): no second sigmoid.
    /// Both readings are that probability, clamped; the alarm one is calibrated like every other. Not finite gives no reading.
    static func windowScore(probabilityOfGenuine p: Float) -> GuardianMode.WindowScore? {
        guard p.isFinite else { return nil }
        let clamped = min(1, max(0, p))
        return GuardianMode.WindowScore(alarm: calibrate(clamped), genuine: clamped)
    }

    /// The two readings from the two output values of a run. Values that are not finite give no reading.
    static func windowScore(bonafide: Float, spoof: Float) -> GuardianMode.WindowScore? {
        guard bonafide.isFinite, spoof.isFinite else { return nil }
        let alarm = calibrate(1.0 / (1.0 + exp(-bonafide)))
        // Two-class probability of the genuine class, computed on the difference so that it cannot overflow.
        let genuine = 1.0 / (1.0 + exp(spoof - bonafide))
        return GuardianMode.WindowScore(alarm: alarm, genuine: min(1, max(0, genuine)))
    }

    static func calibrate(_ raw: Float) -> Float {
        guard raw >= genuineFloor else { return raw }
        return displayFloor + (raw - genuineFloor) / (1 - genuineFloor) * (1 - displayFloor)
    }
}
