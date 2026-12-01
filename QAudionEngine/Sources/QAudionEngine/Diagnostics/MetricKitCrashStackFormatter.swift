import Foundation

/// Formats the thread list of an `MXCrashDiagnostic.callStackTree` (already decoded from its JSON) into short
/// log lines, so a crash can be triaged even when the thread MetricKit attributed is not the one that crashed (it is
/// often an idle run loop).
///
/// Every thread is listed, with its innermost frames; the output is bounded by a line budget, not by a number of
/// threads. A thread that MetricKit reports with no frames at all is flagged (`empty=1`), because that is the signature of
/// a stack that could not be walked, not of an idle thread.
///
/// Every line is plain ASCII and built to survive the on-device log redactor (`LogRedactor.redact` and
/// `redactStructured`): no run of 20 or more characters from `[A-Za-z0-9+/=_-]` (the binary UUID is written with
/// dots between its groups, 8.4.4.4.12, never as one dashed run), no comma-separated number lists, one number per
/// token, binary names cut to 18 characters. To read a `uuid=` value back, replace the dots with dashes. The shapes are
/// also a closed grammar of the log shipper (`scripts/ship-ios-logs.py`, `_RE_CRASH_FULL`): a change here needs the same
/// change there.
///
/// Frame numbering: `f0` is the innermost frame (where the thread was when it crashed or was sampled), `f1` its
/// caller, and so on. MetricKit lists a stack outermost first; this walks the chain to its leaf and prints the last
/// `maxFramesPerThread` frames in reverse.
public enum MetricKitCrashStackFormatter {

    public static let maxFramesPerThread = 4
    /// Upper bound of the lines of one crash (header, binaries and thread lines together).
    public static let maxLines = 320
    public static let maxBinaryNameLength = 18
    public static let prefix = "[MetricKit] "

    public static func lines(from root: [String: Any],
                             maxFrames: Int = MetricKitCrashStackFormatter.maxFramesPerThread,
                             maxLines: Int = MetricKitCrashStackFormatter.maxLines) -> [String] {
        guard let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        var attributed: [Int] = []
        for (i, s) in stacks.enumerated() where (s["threadAttributed"] as? Bool) == true {
            attributed.append(i)
        }
        let chosen: Int = attributed.first ?? 0
        let pick: String = attributed.isEmpty ? "first" : "attributed"

        // The chosen thread first, then the rest by index.
        var order: [Int] = [chosen]
        for i in stacks.indices where i != chosen { order.append(i) }

        // Threads are taken in that order while the line budget lasts (the header takes one line). The chosen thread is
        // always taken.
        var shown: [ThreadFrames] = []
        var binaries: [String] = []
        var seen = Set<String>()
        var used = 1
        for i in order {
            let roots = (stacks[i]["callStackRootFrames"] as? [[String: Any]]) ?? []
            let chain = flatten(roots)
            let top: [[String: Any]] = Array(chain.suffix(max(maxFrames, 0)).reversed())
            let isAttributed = (stacks[i]["threadAttributed"] as? Bool) == true
            let frames: [Frame] = top.map { frame(from: $0) }
            var fresh: [String] = []
            var freshKeys = Set<String>()
            for f in frames {
                let key = f.name + "|" + f.uuid
                if seen.contains(key) || freshKeys.contains(key) { continue }
                freshKeys.insert(key)
                fresh.append(key)
            }
            let cost = 1 + frames.count + fresh.count
            if !shown.isEmpty && used + cost > maxLines { continue }
            used += cost
            for key in fresh {
                seen.insert(key)
                binaries.append(key)
            }
            shown.append(ThreadFrames(index: i, attributed: isAttributed, total: chain.count, frames: frames))
        }

        var out: [String] = []
        var head: String = prefix
        head += "crash threads total=" + String(stacks.count)
        head += " attributed=" + (attributed.first.map { String($0) } ?? "none")
        head += " attributed_count=" + String(attributed.count)
        head += " chosen=" + String(chosen)
        head += " pick=" + pick
        head += " shown=" + String(shown.count)
        out.append(head)

        // One line per binary (name + UUID), in order of first use.
        for key in binaries {
            let parts = key.components(separatedBy: "|")
            var line: String = prefix
            line += "bin " + (parts.first ?? "?") + " uuid=" + (parts.count > 1 ? parts[1] : "?")
            out.append(line)
        }

        for t in shown {
            var line: String = prefix
            line += "thread " + String(t.index)
            line += " attr=" + (t.attributed ? "1" : "0")
            line += " frames=" + String(t.total)
            line += " shown=" + String(t.frames.count)
            if t.total == 0 { line += " empty=1" }
            out.append(line)
            for (j, f) in t.frames.enumerated() {
                var fl: String = prefix
                fl += "t" + String(t.index) + " f" + String(j) + " " + f.name
                fl += " + " + String(f.offset)
                out.append(fl)
            }
        }
        return out
    }

    /// `[MetricKit] crash reason exc <name> cls <class>` from the Objective-C exception that ended the process, nil when
    /// neither is known. The composed message is not written: it can hold text of the user's content.
    public static func reasonLine(exceptionName: String?, className: String?) -> String? {
        // "NSInvalidArgumentException" is 26 characters: without the common suffix it fits the cut.
        let name = exceptionName.map { raw -> String in
            cleanToken(raw.hasSuffix("Exception") && raw.count > 9 ? String(raw.dropLast(9)) : raw)
        }
        let cls = className.map { cleanToken($0) }
        if name == nil && cls == nil { return nil }
        var line: String = prefix
        line += "crash reason exc " + (name ?? "?") + " cls " + (cls ?? "?")
        return line
    }

    /// `[MetricKit] crash vm kind=<region> prot=<cur>/<max>` from `virtualMemoryRegionInfo` (the report of the memory
    /// region the faulting address belongs to), nil when there is none. Addresses and sizes are not written.
    public static func vmRegionLine(_ info: String?) -> String? {
        guard let info, !info.isEmpty else { return nil }
        var kind = "?"
        if info.contains("is not in any region") {
            kind = "unmapped"
        }
        var prot = "-"
        // The line of the region the address falls in starts with the marker `--->`: region type, range, size, rights.
        for rawLine in info.components(separatedBy: "\n") {
            let tokens = rawLine.split(separator: " ", omittingEmptySubsequences: true).map { String($0) }
            guard let marker = tokens.firstIndex(of: "--->") else { continue }
            if kind == "?", marker + 1 < tokens.count { kind = cleanToken(tokens[marker + 1]) }
            for t in tokens[(marker + 1)...] where isProtection(t) {
                prot = t
                break
            }
            break
        }
        var line: String = prefix
        line += "crash vm kind=" + kind + " prot=" + prot
        return line
    }

    /// `rwx/rwx` with `-` for a missing right.
    static func isProtection(_ t: String) -> Bool {
        let u = Array(t.unicodeScalars)
        guard u.count == 7, u[3] == "/" else { return false }
        let rights: [(Int, Character)] = [(0, "r"), (1, "w"), (2, "x"), (4, "r"), (5, "w"), (6, "x")]
        for (i, c) in rights {
            let ch = Character(u[i])
            if ch != c && ch != "-" { return false }
        }
        return true
    }

    struct Frame: Equatable {
        let name: String
        let offset: Int
        let uuid: String
    }

    struct ThreadFrames {
        let index: Int
        let attributed: Bool
        let total: Int
        let frames: [Frame]
    }

    /// The path from the first root frame to the first leaf, following the first child at every level. A crash
    /// diagnostic carries one linear chain per thread; a branching tree (not expected) is read along its first branch.
    static func flatten(_ roots: [[String: Any]]) -> [[String: Any]] {
        var chain: [[String: Any]] = []
        var level = roots
        while let first = level.first, chain.count < 4096 {
            chain.append(first)
            level = (first["subFrames"] as? [[String: Any]]) ?? []
        }
        return chain
    }

    static func frame(from f: [String: Any]) -> Frame {
        let name: String = (f["binaryName"] as? String).map { cleanBinaryName($0) } ?? "?"
        let offset = (f["offsetIntoBinaryTextSegment"] as? Int) ?? -1
        let uuid = dottedUUID((f["binaryUUID"] as? String) ?? "")
        return Frame(name: name, offset: offset, uuid: uuid)
    }

    /// Letters, digits, `_` and `-` only, `.dylib` / `.framework` dropped, cut to `maxBinaryNameLength`;
    /// `?` when nothing is left.
    static func cleanBinaryName(_ raw: String) -> String {
        var s = raw
        for suffix in [".dylib", ".framework"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return cleanToken(s)
    }

    /// Letters, digits, `_` and `-` only (anything else becomes `_`), cut to `maxBinaryNameLength`; `?` when nothing is left.
    static func cleanToken(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            let v = ch.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x5F || v == 0x2D
            out.append(ok ? Character(ch) : "_")
            if out.count >= maxBinaryNameLength { break }
        }
        return out.isEmpty ? "?" : out
    }

    /// `8.4.4.4.12` hex groups from a UUID string in any common spelling; `?` when it does not hold 32 hex digits.
    static func dottedUUID(_ raw: String) -> String {
        var hex: [Character] = []
        for ch in raw where ch.isHexDigit { hex.append(ch) }
        guard hex.count == 32 else { return "?" }
        let groups = [8, 4, 4, 4, 12]
        var parts: [String] = []
        var at = 0
        for g in groups {
            parts.append(String(hex[at..<(at + g)]).uppercased())
            at += g
        }
        return parts.joined(separator: ".")
    }
}
