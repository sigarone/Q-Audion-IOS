import Foundation

public enum EarbudLinkIdentity {

    public static func concernsCurrentLink(callback: UUID, current: UUID?) -> Bool {
        guard let current = current else { return false }
        return callback == current
    }
}
