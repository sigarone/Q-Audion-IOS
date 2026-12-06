import Foundation

/// Speaker embedding of a stretch of 16 kHz speech: filter-bank features, one model run, a unit-length vector of
/// `embeddingDimension` values.
///
/// The model session is the one of the process (`SpeakerModel.shared`), shared with the contact-voice engine:
/// CPU execution provider, one thread, so the same audio gives the same vector on every device. The session is
/// opened by the first embedding and closed when no call holds a lease any more (`beginUse` / `endUse`). The
/// model file's hash is checked when the session is opened.
///
/// `embed` may be called from several threads: the features are computed per call and the model run takes no
/// lock of this type.
public final class CamPlusSpeakerEmbedder: @unchecked Sendable {
    public static let embeddingDimension = 512

    public enum CamPlusError: Error {
        case modelNotLoaded
        case inferenceFailed(String)
        case runtimeUnavailable
        case integrityCheckFailed
    }

    public static let shared = CamPlusSpeakerEmbedder()
    /// How long the model stays loaded after a run that held no lease.
    static let unleasedCloseSeconds: Double = 10

    private static let trustedHash = "357a834f702b80161e5b981182c038e18553c1f2ca752ed6cec2052365d4129b"

    private let fbank = KaldiFbankExtractor()
    private let lock = NSLock()
    private var verified = false

    /// True once the model file has been opened with the pinned hash.
    public var integrityVerified: Bool { lock.lock(); defer { lock.unlock() }; return verified }

    public init() {}

    /// A call may need embeddings from now on: holds the shared session open once it is loaded.
    public func beginUse() {
        SpeakerModel.shared.retain()
    }

    /// The call is over. The session is closed when no other user holds it.
    public func endUse() {
        SpeakerModel.shared.release()
    }

    /// Frames per block of the exported graph: it is given a multiple of this many fbank frames
    /// (`modelFrames(from:)`).
    static let frameBlock = 200

    /// The fbank frames the model is given for a signal whose `KaldiFbankExtractor` output is `frames`: the first
    /// `200 * floor(T / 200)` of the `T` frames, with the per-bin mean of exactly those frames removed. `nil` for fewer
    /// than 200 frames (a signal shorter than 2 s).
    ///
    /// The exported graph takes frame counts that are multiples of 200 (`ceil(T / 2)` a multiple of 100), so a 3 s
    /// window (300 frames) is embedded from its first 2 s, a 4 s window (400 frames) whole, and a 9 s recording (906
    /// frames) from its first 8 s. The extractor has already removed the mean of all its frames; removing the mean of the
    /// kept ones from that leaves the kept frames minus their own mean, the normalization over what the model sees.
    /// The input is not modified.
    static func modelFrames(from frames: [[Float]]) -> [[Float]]? {
        let keep = (frames.count / frameBlock) * frameBlock
        guard keep > 0 else { return nil }
        let numMel = frames[0].count
        var mean = [Double](repeating: 0, count: numMel)
        for t in 0..<keep {
            for m in 0..<numMel { mean[m] += Double(frames[t][m]) }
        }
        for m in 0..<numMel { mean[m] /= Double(keep) }
        var kept = [[Float]]()
        kept.reserveCapacity(keep)
        for t in 0..<keep {
            var row = frames[t]
            for m in 0..<numMel { row[m] = Float(Double(row[m]) - mean[m]) }
            kept.append(row)
        }
        return kept
    }

    public func embed(pcm16kMono: [Float]) throws -> [Float] {
        guard let frames = Self.modelFrames(from: fbank.extract(pcm16kMono)) else {
            throw CamPlusError.inferenceFailed("fewer than \(Self.frameBlock) fbank frames (input shorter than 2 s)")
        }
        #if !targetEnvironment(simulator)
        guard let model = SpeakerModel.embedder(expectedSha256: Self.trustedHash) else {
            throw CamPlusError.runtimeUnavailable
        }
        lock.lock()
        verified = true
        lock.unlock()
        let numFrames = frames.count
        let numMel = frames[0].count
        guard numMel == VoiceEmbedderShape.mel else {
            throw CamPlusError.inferenceFailed("unexpected feature width \(numMel)")
        }
        var flat = [Float](repeating: 0, count: numFrames * numMel)
        for t in 0..<numFrames {
            for m in 0..<numMel {
                flat[t * numMel + m] = frames[t][m]
            }
        }
        let embedding = model.run(features: flat, frames: numFrames)
        // A window that is embedded after its call gave the lease back (or outside any call) loaded the model
        // with nobody holding it: it is closed again shortly after the last such run.
        if SpeakerModel.shared.leaseCount == 0 {
            SpeakerModel.shared.closeIfUnusedLater(after: Self.unleasedCloseSeconds)
        }
        guard let embedding else {
            throw CamPlusError.inferenceFailed("model run failed")
        }
        return l2Normalize(embedding)
        #else
        throw CamPlusError.runtimeUnavailable
        #endif
    }

    private func l2Normalize(_ v: [Float]) -> [Float] {
        var sumSq: Float = 0
        for x in v { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 1e-9 else { return v }
        return v.map { $0 / norm }
    }
}
