import Foundation

/// The lines the media library writes to the process's own stderr, as the stdout/stderr tee sees them.
///
/// The library writes every message of INFO severity and above to stderr as `(file.ext:123): text`. Its debug
/// severity cannot be raised from the app on the pinned library revision (the setter the SDK exposes updates a
/// value that the write path no longer reads), so the tee cannot rely on that setting to keep INFO lines out of
/// the log ring. The two rules here do it instead:
/// - a line of that shape read from the pipe is the library's direct copy, of unknown severity: it is dropped
///   (`isDirectCopy`), before any redaction work is spent on it;
/// - the warnings and errors are delivered to the app by a severity-filtered callback, which prints them again
///   behind `forwardMark`; the tee removes the mark and records the line as it always did (`forwarded`).
/// So the ring holds the library's warnings and errors in their usual shape, and none of its INFO lines.
public enum NativeLogLines {
    /// Prefix of a line the severity-filtered callback prints. Not a shape the library or the app prints itself.
    public static let forwardMark = "~w~ "

    /// The line to print for a library message of warning severity or above: marked, without the trailing line
    /// feed of the message. Nil for an empty message.
    public static func marked(_ message: String) -> String? {
        var end = message.endIndex
        while end > message.startIndex {
            let previous = message.index(before: end)
            guard message[previous].isNewline else { break }
            end = previous
        }
        guard end > message.startIndex else { return nil }
        return forwardMark + message[message.startIndex..<end]
    }

    /// The original line if `line` carries the mark, nil otherwise.
    public static func forwarded(_ line: String) -> String? {
        guard line.hasPrefix(forwardMark) else { return nil }
        return String(line.dropFirst(forwardMark.count))
    }

    /// True for `(name.ext:digits): ...`: `name` of letters, digits, `_`, `-`, `+` or `.`, a source extension, at
    /// least one digit. Only the head of the line is read (at most `maxHead` bytes), with no allocation.
    public static func isDirectCopy(_ line: String) -> Bool {
        var utf8 = line.utf8.makeIterator()
        guard utf8.next() == UInt8(ascii: "(") else { return false }
        var nameLength = 0
        var lastDot = -1
        var extensionBytes: [UInt8] = []
        var scanned = 1
        // The file name, up to the colon.
        while let byte = utf8.next() {
            scanned += 1
            if scanned > maxHead { return false }
            if byte == UInt8(ascii: ":") { break }
            let isNameByte = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F || byte == 0x2D || byte == 0x2B || byte == 0x2E
            guard isNameByte else { return false }
            if byte == 0x2E {
                lastDot = nameLength
                extensionBytes.removeAll(keepingCapacity: true)
            } else if lastDot >= 0 {
                extensionBytes.append(byte)
            }
            nameLength += 1
        }
        guard lastDot > 0, sourceExtensions.contains(where: { Array($0.utf8) == extensionBytes }) else { return false }
        // The line number, then "): ".
        var digits = 0
        var closing: [UInt8] = []
        while let byte = utf8.next() {
            scanned += 1
            if scanned > maxHead { return false }
            if byte >= 0x30 && byte <= 0x39, closing.isEmpty {
                digits += 1
                continue
            }
            closing.append(byte)
            if closing.count == 3 { break }
        }
        return digits > 0 && closing == [UInt8(ascii: ")"), UInt8(ascii: ":"), UInt8(ascii: " ")]
    }

    static let maxHead = 96
    static let sourceExtensions = ["cc", "mm", "m", "h", "c", "cpp"]
}
