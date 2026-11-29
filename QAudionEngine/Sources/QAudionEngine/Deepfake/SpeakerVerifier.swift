import Foundation

/// Speaker verification of the owner's own voice with neural speaker embeddings.
///
/// The owner paths use it: the continuity monitor, the enrollment screen, the voice gate and the voice unlock. It holds ONE
/// enrolled template (`startEnrollment`, `processEnrollmentFrame`, `finishEnrollment`, `importTemplate`, `exportTemplate`) and
/// scores audio against it (`cosine`, `embed`). The contact-voice check has its own engine (`Voice/`); nothing of the
/// contacts' voices goes through this class.
///
/// **Embedding computation (512 dimensions):**
/// 1. Concatenate accumulated raw PCM frames (48kHz, this app's native rate)
/// 2. Resample to 16kHz (the model's required input rate)
/// 3. Extract 80-dim log-mel fbank features via `KaldiFbankExtractor`
///    (Kaldi-compatible frontend, a DIFFERENT feature type
///    from `LfccExtractor`, do not conflate the two)
/// 4. Run the ONNX inference via `CamPlusSpeakerEmbedder` -> L2-normalized
///    512-dim embedding. The model is given the first `200 * floor(T / 200)`
///    fbank frames (`CamPlusSpeakerEmbedder.modelFrames(from:)`): 2 s is the
///    least that gives an embedding, a 4 s window is used whole.
///
/// The score is the raw cosine similarity, `[-1, 1]` (`OwnerContinuityMonitor` thresholds it directly).
///
/// Thread-safety: a single `NSLock` guards ALL mutable state. The expensive embed call runs outside the lock.
public final class SpeakerVerifier: @unchecked Sendable {
    public enum State { case idle; case enrolling; case ready }

    public static let embeddingDimension = CamPlusSpeakerEmbedder.embeddingDimension
    /// Native PCM sample rate this app's call pipeline captures/feeds at.
    public static let nativeSampleRate = LfccExtractor.sampleRate

    /// Silence gate on a normalized-float RMS, the same threshold Android derives from `AudioConstants.VAD_RMS_THRESHOLD_INT16
    /// / 32768` (360.0 / 32768.0). `ContactVoiceVerifier`'s whole-tick gate compares against this same threshold.
    static let voiceActivityRmsThreshold: Float = 360.0 / 32_768.0

    private let embedder: any SpeakerEmbedding
    private let lock = NSLock()

    private var state: State = .idle
    private var enrollmentFrames: [[Float]] = []
    private var storedTemplate: [Float]?

    private let enrollmentMinSamples = 3 * SpeakerVerifier.nativeSampleRate  // 3 seconds

    /// - Parameter embedder: REQUIRED, no default. In the app this is
    ///   ALWAYS `CamPlusSpeakerEmbedder.shared` (a default-constructed
    ///   fallback would load a second ~30MB ONNX session per call site).
    ///   Typed as the `SpeakerEmbedding` protocol so this state machine can be
    ///   tested without a live ONNX session; the production path is
    ///   byte-identical, only the test target passes anything else.
    public init(embedder: any SpeakerEmbedding) {
        self.embedder = embedder
    }

    // MARK: - Enrollment

    public func startEnrollment() {
        lock.lock(); defer { lock.unlock() }
        state = .enrolling
        enrollmentFrames.removeAll()
    }

    /// Feeds one raw PCM frame (Int16, mono, `Self.nativeSampleRate`) into
    /// the enrollment accumulator. Unlike a per-frame feature pipeline,
    /// this does NOT run any per-frame extraction — the model embeds the WHOLE
    /// accumulated buffer at once in `finishEnrollment()`, so this just
    /// converts+buffers the raw samples.
    public func processEnrollmentFrame(_ pcmFrame: Data) {
        lock.lock(); defer { lock.unlock() }
        guard state == .enrolling else { return }
        let floats = Self.pcmToFloat(pcmFrame)
        guard !floats.isEmpty else { return }
        enrollmentFrames.append(floats)
    }

    public func finishEnrollment() -> Bool {
        lock.lock()
        guard state == .enrolling, sampleCount(enrollmentFrames) >= enrollmentMinSamples else {
            lock.unlock()
            return false
        }
        let frames = enrollmentFrames
        lock.unlock()

        guard let embedding = try? computeEmbedding(from: frames) else {
            lock.lock(); state = .idle; lock.unlock()
            return false
        }
        lock.lock()
        storedTemplate = embedding
        state = .ready
        lock.unlock()
        return true
    }

    /// The cosine of raw PCM (Int16, mono, `Self.nativeSampleRate`) against the
    /// stored template, in `[-1, 1]`, or `nil` when there is no score: not ready,
    /// no audio, or no embedding (the model is unavailable or the audio is too
    /// short).
    ///
    /// The embedder needs at least 2 s of audio (`CamPlusSpeakerEmbedder.embed`)
    /// and uses all of a 4 s window, so pass a window, never a 20 ms frame.
    ///
    /// Expensive: runs the full embedding computation on every call. Callers on a real-time audio path must not call it
    /// per frame; `OwnerContinuityMonitor` buffers a 4 s window first.
    public func cosine(pcmFrame: Data) -> Float? {
        lock.lock()
        guard state == .ready, storedTemplate != nil else { lock.unlock(); return nil }
        lock.unlock()

        let floats = Self.pcmToFloat(pcmFrame)
        guard !floats.isEmpty else { return nil }
        return cosine(pcm16k: Self.resampleTo16k(floats, fromHz: Self.nativeSampleRate))
    }

    /// `cosine(pcmFrame:)` for audio that is already mono 16 kHz.
    public func cosine(pcm16k: [Float]) -> Float? {
        lock.lock()
        guard state == .ready, storedTemplate != nil else { lock.unlock(); return nil }
        lock.unlock()

        guard !pcm16k.isEmpty, let embedding = try? embedder.embed(pcm16kMono: pcm16k) else { return nil }

        // Re-read the template AFTER the (unlocked, potentially slow) embed
        // call — a concurrent reset()/re-enrollment could have changed or
        // cleared it while this was running.
        lock.lock()
        let currentTemplate = storedTemplate
        lock.unlock()
        guard let currentTemplate else { return nil }
        return cosineSimilarity(currentTemplate, embedding)
    }

    /// The embedding of audio that is already mono 16 kHz, or `nil` when there is none (no audio, the model is
    /// unavailable or the audio is too short). Independent of the stored template: the owner monitor takes one
    /// embedding per window and uses it both to learn the template and to score against it.
    public func embed(pcm16k: [Float]) -> [Float]? {
        guard !pcm16k.isEmpty else { return nil }
        return try? embedder.embed(pcm16kMono: pcm16k)
    }

    /// The cosine of an embedding (see `embed(pcm16k:)`) against the stored template, in `[-1, 1]`, or `nil` when
    /// not ready.
    public func cosine(embedding: [Float]) -> Float? {
        lock.lock(); defer { lock.unlock() }
        guard state == .ready, let template = storedTemplate else { return nil }
        return cosineSimilarity(template, embedding)
    }

    public func getState() -> State { lock.lock(); defer { lock.unlock() }; return state }

    /// Export the enrolled template for external persistence (e.g.
    /// `VoiceprintStore`). `nil` while not yet `.ready`. Callers own what
    /// happens to the returned vector — this class never persists anything
    /// itself.
    public func exportTemplate() -> [Float]? { lock.lock(); defer { lock.unlock() }; return storedTemplate }

    /// Restore a previously-persisted template into a freshly-constructed
    /// verifier so it can serve `cosine(pcm16k:)` calls without
    /// re-running enrollment. Moves straight to `.ready`.
    public func importTemplate(_ template: [Float]) {
        lock.lock()
        storedTemplate = template
        state = .ready
        lock.unlock()
    }

    /// Resets to `.idle`, clearing every piece of mutable state.
    public func reset() {
        lock.lock()
        state = .idle
        enrollmentFrames.removeAll()
        storedTemplate = nil
        lock.unlock()
    }

    // MARK: - Internals

    private func computeEmbedding(from frames: [[Float]]) throws -> [Float] {
        var signal: [Float] = []
        signal.reserveCapacity(frames.reduce(0) { $0 + $1.count })
        for f in frames { signal.append(contentsOf: f) }
        let resampled = Self.resampleTo16k(signal, fromHz: Self.nativeSampleRate)
        return try embedder.embed(pcm16kMono: resampled)
    }

    /// Downsample to 16kHz via simple block-averaging — no anti-alias
    /// filter; acceptable for a speaker-embedding frontend the same way
    /// it's acceptable for the deepfake models that already do this. No-op
    /// if already at 16kHz.
    ///
    /// Internal so `ContactVoiceVerifier` can reuse this resampler for the deepfake classifier's own 16kHz input.
    static func resampleTo16k(_ signal: [Float], fromHz: Int) -> [Float] {
        guard fromHz != KaldiFbankExtractor.sampleRate, !signal.isEmpty else { return signal }
        let factor = max(fromHz / KaldiFbankExtractor.sampleRate, 1)
        let outLen = signal.count / factor
        guard outLen > 0 else { return [] }
        var out = [Float](repeating: 0, count: outLen)
        for i in 0..<outLen {
            var sum: Float = 0
            let base = i * factor
            for j in 0..<factor { sum += signal[base + j] }
            out[i] = sum / Float(factor)
        }
        return out
    }

    /// Internal so `ContactVoiceVerifier` can reuse this Int16 to Float conversion for its own 16kHz rolling buffer.
    static func pcmToFloat(_ data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        var floats = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<count { floats[i] = Float(int16Ptr[i]) / 32768.0 }
        }
        return floats
    }

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        let dim = min(a.count, b.count)
        var dot: Float = 0, normA: Float = 0, normB: Float = 0
        for i in 0..<dim { dot += a[i] * b[i]; normA += a[i] * a[i]; normB += b[i] * b[i] }
        let denom = sqrt(normA) * sqrt(normB)
        return denom > 0 ? dot / denom : 0
    }

    /// Samples in a list of frames.
    private func sampleCount(_ frames: [[Float]]) -> Int {
        var total = 0
        for frame in frames { total += frame.count }
        return total
    }
}
