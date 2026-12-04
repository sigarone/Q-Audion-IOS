import Foundation

@MainActor
public final class EarbudSasPrompter {

    /// What the confirmation dialog shows. `Identifiable` by its `token`: each question is its own sheet.
    public struct Prompt: Equatable, Identifiable, Sendable {
        /// The full 32-byte pair_id.
        public let pairId: Data
        /// `EarbudPairTranscript.sasWords`: six words.
        public let words: [String]
        /// `EarbudPairTranscript.sasFingerprintDisplay`: 16 hex characters in groups of four.
        public let fingerprint: String
        public let token: UInt64
        public var id: UInt64 { token }
    }

    /// The open question, nil when there is none.
    public private(set) var current: Prompt?

    /// Called with the new `current` every time it changes (a question opens, an answer closes it).
    public var onChange: ((Prompt?) -> Void)?

    private var continuation: CheckedContinuation<Bool, Never>?
    private var lastToken: UInt64 = 0

    public init() {}

    public func ask(pairId: Data) async -> Bool {
        guard continuation == nil,
              let words = EarbudPairTranscript.sasWords(pairId: pairId),
              let fingerprint = EarbudPairTranscript.sasFingerprintDisplay(pairId: pairId) else {
            return false
        }
        lastToken &+= 1
        let prompt = Prompt(pairId: pairId, words: words, fingerprint: fingerprint, token: lastToken)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: false)
                    return
                }
                self.continuation = cont
                self.current = prompt
                self.onChange?(prompt)
            }
        } onCancel: {
            Task { @MainActor in self.finish(false) }
        }
    }

    @discardableResult
    public func confirm(_ prompt: Prompt) -> Bool { answer(prompt, true) }

    @discardableResult
    public func reject(_ prompt: Prompt) -> Bool { answer(prompt, false) }

    public func reject() { finish(false) }

    private func answer(_ prompt: Prompt, _ value: Bool) -> Bool {
        guard let open = current, open.token == prompt.token else { return false }
        finish(value)
        return true
    }

    private func finish(_ answer: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        current = nil
        onChange?(nil)
        cont.resume(returning: answer)
    }
}
