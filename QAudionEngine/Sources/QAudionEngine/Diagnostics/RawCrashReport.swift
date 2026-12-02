import Foundation

/// The raw crash record the app's signal handler writes (`CrashReporter`, QAudionApp), and its reader.
///
/// The handler is async-signal-safe: it only copies bytes into a buffer allocated at launch and calls `write(2)`. So
/// the record is a few plain lines, no symbol names, and the next launch turns it into the text the log pipeline and
/// the `app.crash` telemetry already consume. Format, one item per line:
///
///   QACRASH1
///   ver=<app version>
///   img=<main binary name> uuid=<8.4.4.4.12 hex> load=0x<hex> size=0x<hex>
///   sig=<signal number>
///   ts=<unix seconds>
///   main=<1 when the main thread crashed, else 0>
///   bt=<number of addresses>
///   0x<16 hex digits>            (one line per address, innermost first)
///   fatal=<Swift runtime message, optional, ASCII only>
///
/// `load` is the runtime address of the main binary's Mach-O header, `size` the length of its `__TEXT` segment. A
/// frame inside `[load, load + size)` is printed as `<name> + <offset>` with `offset = address - load`, the shape
/// `scripts/symbolicate.py` resolves against the dSYM of that build (the UUID names the build).
///
/// The other loaded images are listed right after `img=`, one line each, in the same shape
/// (`lib=<name> uuid=<8.4.4.4.12 hex> load=0x<hex> size=0x<hex>`), and the handler adds the thread that faulted
/// (`tid=<decimal thread id>`, `tname=<thread name or ->`). With them every frame that falls inside a loaded image
/// is printed as `<image> + <decimal offset>`, with no hexadecimal address at all (`logLines`).
public struct RawCrashReport: Equatable {

    public static let magic = "QACRASH1"
    public static let maxAddresses = 64
    /// Images kept in the table (the handler's buffer is sized from it at launch).
    public static let maxImages = 400
    /// First characters of a thread name that are written.
    public static let maxThreadNameLength = 19
    public static let logPrefix = "[Crash] "

    /// One loaded Mach-O image: file name, build UUID (8.4.4.4.12), header address and `__TEXT` size.
    public struct Image: Equatable {
        public var name: String
        public var uuid: String
        public var load: UInt64
        public var size: UInt64

        public init(name: String, uuid: String, load: UInt64, size: UInt64) {
            self.name = name
            self.uuid = uuid
            self.load = load
            self.size = size
        }

        func contains(_ address: UInt64) -> Bool {
            return size > 0 && address >= load && address - load < size
        }
    }

    public var appVersion: String
    public var imageName: String
    public var imageUUID: String
    public var loadAddress: UInt64
    public var textSize: UInt64
    public var signal: Int32
    public var timestampSec: Int64
    public var mainThread: Bool
    public var addresses: [UInt64]
    public var fatal: String
    /// The other loaded images (the main one is `imageName`).
    public var images: [Image]
    /// The thread that faulted: the system thread id and its name (empty when it had none).
    public var threadId: UInt64
    public var threadName: String

    public init(appVersion: String, imageName: String, imageUUID: String, loadAddress: UInt64, textSize: UInt64,
                signal: Int32, timestampSec: Int64, mainThread: Bool, addresses: [UInt64], fatal: String,
                images: [Image] = [], threadId: UInt64 = 0, threadName: String = "") {
        self.appVersion = appVersion
        self.imageName = imageName
        self.imageUUID = imageUUID
        self.loadAddress = loadAddress
        self.textSize = textSize
        self.signal = signal
        self.timestampSec = timestampSec
        self.mainThread = mainThread
        self.addresses = addresses
        self.fatal = fatal
        self.images = images
        self.threadId = threadId
        self.threadName = threadName
    }

    // MARK: - Writer side (run at launch, not in the handler)

    /// The fixed first lines (the main binary, then the other loaded images), built once at launch and copied into the
    /// handler's buffer.
    public static func preamble(appVersion: String, imageName: String, imageUUID: String,
                                loadAddress: UInt64, textSize: UInt64, images: [Image] = []) -> String {
        var s = magic + "\n"
        s += "ver=" + sanitizeToken(appVersion, fallback: "0.0.0") + "\n"
        s += "img=" + sanitizeToken(imageName, fallback: "QAudionApp")
        s += " uuid=" + MetricKitCrashStackFormatter.dottedUUID(imageUUID)
        s += " load=0x" + hex16(loadAddress)
        s += " size=0x" + hex16(textSize) + "\n"
        for image in images.prefix(maxImages) where image.size > 0 {
            s += "lib=" + sanitizeToken(image.name, fallback: "?")
            s += " uuid=" + MetricKitCrashStackFormatter.dottedUUID(image.uuid)
            s += " load=0x" + hex16(image.load)
            s += " size=0x" + hex16(image.size) + "\n"
        }
        return s
    }

    static func sanitizeToken(_ raw: String, fallback: String) -> String {
        var out = ""
        for ch in raw.unicodeScalars {
            let v = ch.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F || v == 0x2D || v == 0x2E
            if ok { out.append(Character(ch)) }
            if out.count >= 32 { break }
        }
        return out.isEmpty ? fallback : out
    }

    static func hex16(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: max(0, 16 - digits.count)) + digits
    }

    // MARK: - Reader side

    /// nil unless `text` starts with the magic line and carries a `sig=` line. A record cut short by a handler that
    /// died halfway still parses with whatever was written before the cut.
    public static func parse(_ text: String) -> RawCrashReport? {
        let lines = text.components(separatedBy: "\n")
        guard lines.first == magic else { return nil }
        var r = RawCrashReport(appVersion: "0.0.0", imageName: "QAudionApp", imageUUID: "?", loadAddress: 0,
                               textSize: 0, signal: 0, timestampSec: 0, mainThread: false, addresses: [], fatal: "")
        var haveSignal = false
        for line in lines.dropFirst() {
            if line.hasPrefix("ver=") {
                r.appVersion = String(line.dropFirst(4))
            } else if line.hasPrefix("img=") {
                for token in line.dropFirst(4).split(separator: " ") {
                    if token.hasPrefix("uuid=") {
                        r.imageUUID = String(token.dropFirst(5))
                    } else if token.hasPrefix("load=0x") {
                        r.loadAddress = UInt64(token.dropFirst(7), radix: 16) ?? 0
                    } else if token.hasPrefix("size=0x") {
                        r.textSize = UInt64(token.dropFirst(7), radix: 16) ?? 0
                    } else if !token.contains("=") {
                        r.imageName = String(token)
                    }
                }
            } else if line.hasPrefix("lib=") {
                if r.images.count < maxImages {
                    var image = Image(name: "?", uuid: "?", load: 0, size: 0)
                    for token in line.dropFirst(4).split(separator: " ") {
                        if token.hasPrefix("uuid=") {
                            image.uuid = String(token.dropFirst(5))
                        } else if token.hasPrefix("load=0x") {
                            image.load = UInt64(token.dropFirst(7), radix: 16) ?? 0
                        } else if token.hasPrefix("size=0x") {
                            image.size = UInt64(token.dropFirst(7), radix: 16) ?? 0
                        } else if !token.contains("=") {
                            image.name = String(token)
                        }
                    }
                    if image.size > 0 { r.images.append(image) }
                }
            } else if line.hasPrefix("tid=") {
                r.threadId = UInt64(line.dropFirst(4)) ?? 0
            } else if line.hasPrefix("tname=") {
                let v = String(line.dropFirst(6))
                r.threadName = v == "-" ? "" : v
            } else if line.hasPrefix("sig=") {
                if let v = Int32(line.dropFirst(4)) {
                    r.signal = v
                    haveSignal = true
                }
            } else if line.hasPrefix("ts=") {
                r.timestampSec = Int64(line.dropFirst(3)) ?? 0
            } else if line.hasPrefix("main=") {
                r.mainThread = line.dropFirst(5) == "1"
            } else if line.hasPrefix("0x") {
                if r.addresses.count < maxAddresses, let a = UInt64(line.dropFirst(2), radix: 16) {
                    r.addresses.append(a)
                }
            } else if line.hasPrefix("fatal=") {
                r.fatal = String(line.dropFirst(6))
            }
        }
        return haveSignal ? r : nil
    }

    public static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS:  return "SIGBUS"
        case SIGILL:  return "SIGILL"
        case SIGFPE:  return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        default:      return "SIG?"
        }
    }

    public func contains(_ address: UInt64) -> Bool {
        return textSize > 0 && address >= loadAddress && address - loadAddress < textSize
    }

    /// The image an address falls in (the main binary first), with the offset from its header; nil for an address that is
    /// inside none of the loaded images (JIT code, a heap or stack address, an image loaded after launch).
    public func resolve(_ address: UInt64) -> (name: String, uuid: String, offset: UInt64)? {
        if contains(address) {
            return (imageName, MetricKitCrashStackFormatter.dottedUUID(imageUUID), address - loadAddress)
        }
        for image in images where image.contains(address) {
            return (image.name, MetricKitCrashStackFormatter.dottedUUID(image.uuid), address - image.load)
        }
        return nil
    }

    /// The lines of the crash for the log, every one with the prefix `[Crash] ` (the tag `[CrashReporter]` is eaten by the
    /// log redactors) and with no hexadecimal address: a frame is `<image name> + <decimal offset>`. The shapes are a closed
    /// grammar of the log shipper (`_RE_CRASH_FULL` in `scripts/ship-ios-logs.py`); a change here needs the same change
    /// there.
    ///
    ///   [Crash] begin
    ///   [Crash] rec app_ver=<version> sig=<n> name=<SIGxxx> main=<0|1> tid=<n> tname=<name or -> ts=<unix s> frames=<n>
    ///   [Crash] img <image> uuid=<8.4.4.4.12>            (once per image a frame falls in)
    ///   [Crash] fr <index> <image> + <offset>            (or `fr <index> ?` for an address in no loaded image)
    ///   [Crash] fatal at=<File.swift:line or -> why=<kind>
    ///   [Crash] ctx <call context, only when it has the exact known shape>
    ///   [Crash] end
    ///
    /// The Swift runtime message is not written: it can hold values of the user. Its file and line and a closed kind
    /// (index, nil, dupkey, overflow, cast, precond, other) are.
    public func logLines(context: String?) -> [String] {
        var out: [String] = [RawCrashReport.logPrefix + "begin"]
        var rec = RawCrashReport.logPrefix + "rec app_ver=" + RawCrashReport.sanitizeToken(appVersion, fallback: "0.0.0")
        rec += " sig=" + String(signal)
        rec += " name=" + RawCrashReport.signalName(signal)
        rec += " main=" + (mainThread ? "1" : "0")
        rec += " tid=" + String(threadId)
        rec += " tname=" + RawCrashReport.threadNameToken(threadName)
        rec += " ts=" + String(timestampSec)
        rec += " frames=" + String(addresses.count)
        out.append(rec)

        var resolved: [(name: String, offset: UInt64)?] = []
        var seen = Set<String>()
        var imageLines: [String] = []
        for a in addresses {
            if let hit = resolve(a) {
                let name = MetricKitCrashStackFormatter.cleanBinaryName(hit.name)
                resolved.append((name: name, offset: hit.offset))
                let key = name + "|" + hit.uuid
                if !seen.contains(key) {
                    seen.insert(key)
                    imageLines.append(RawCrashReport.logPrefix + "img " + name + " uuid=" + hit.uuid)
                }
            } else {
                resolved.append(nil)
            }
        }
        out.append(contentsOf: imageLines)
        for (i, r) in resolved.enumerated() {
            var line = RawCrashReport.logPrefix + "fr " + String(i)
            if let r {
                line += " " + r.name + " + " + String(r.offset)
            } else {
                line += " ?"
            }
            out.append(line)
        }
        if !fatal.isEmpty {
            out.append(RawCrashReport.logPrefix + "fatal at=" + RawCrashReport.fatalLocation(fatal)
                       + " why=" + RawCrashReport.fatalKind(fatal))
        }
        if let context, RawCrashReport.isKnownContext(context) {
            out.append(RawCrashReport.logPrefix + "ctx " + context)
        }
        out.append(RawCrashReport.logPrefix + "end")
        return out
    }

    /// Letters, digits, `_`, `-` and `.`, the first `maxThreadNameLength` characters; `-` when nothing is left.
    static func threadNameToken(_ raw: String) -> String {
        var out = ""
        for ch in raw.unicodeScalars {
            let v = ch.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F || v == 0x2D || v == 0x2E
            out.append(ok ? Character(ch) : "_")
            if out.count >= maxThreadNameLength { break }
        }
        return out.isEmpty ? "-" : out
    }

    /// `File.swift:123` from a Swift runtime message that carries the source position, `-` otherwise. The file name is cut to
    /// 19 characters before the extension.
    static func fatalLocation(_ text: String) -> String {
        guard let r = text.range(of: ".swift:") else { return "-" }
        let head = text[..<r.lowerBound]
        guard let last = head.split(whereSeparator: { $0 == "/" || $0 == " " }).last else { return "-" }
        var stem = ""
        for ch in last.unicodeScalars {
            let v = ch.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F || v == 0x2D || v == 0x2B
            stem.append(ok ? Character(ch) : "_")
            if stem.count >= 19 { break }
        }
        var digits = ""
        for ch in text[r.upperBound...] {
            guard ch.isASCII, ch.isNumber, digits.count < 6 else { break }
            digits.append(ch)
        }
        if stem.isEmpty || digits.isEmpty { return "-" }
        return stem + ".swift:" + digits
    }

    /// A closed kind of the runtime message: index, nil, dupkey, overflow, cast, precond or other.
    static func fatalKind(_ text: String) -> String {
        let t = text.lowercased()
        if t.contains("index out of range") || t.contains("out of bounds") { return "index" }
        if t.contains("unexpectedly found nil") { return "nil" }
        if t.contains("duplicate") { return "dupkey" }
        if t.contains("overflow") || t.contains("division by zero") { return "overflow" }
        if t.contains("cast") { return "cast" }
        if t.contains("precondition") { return "precond" }
        return "other"
    }

    /// The call-context line (`CrashBreadcrumbs.setCallContext`) in its exact known shape: flags, an optional role, an optional
    /// call number and the phase. Anything else is not written.
    static func isKnownContext(_ s: String) -> Bool {
        let pattern = "^in_call=[01] native=[01]( role=[a-z]{1,8})?( call8=[0-9a-f]{4,8})? phase=[a-z_]{1,16}$"
        return s.range(of: pattern, options: .regularExpression) != nil
    }

    /// `<index>   <name>   0x<address> <name> + <offset>` for a frame inside the main binary (the shape
    /// `scripts/symbolicate.py` keys on), `<index>   ?   0x<address>` for any other.
    public func frameLines() -> [String] {
        var out: [String] = []
        for (i, a) in addresses.enumerated() {
            var line = String(i) + "   "
            if contains(a) {
                line += imageName + "   0x" + RawCrashReport.hex16(a)
                line += " " + imageName + " + " + String(a - loadAddress)
            } else {
                line += "?   0x" + RawCrashReport.hex16(a)
            }
            out.append(line)
        }
        return out
    }

    /// Lines for the log, ahead of the report text: build, when, which thread, and the binary identity. Spaces, not `=`,
    /// before the hex values, and no zero padding: `load=0x` plus 16 digits is a 20-character run the redactor eats.
    public func summaryLines() -> [String] {
        var meta = "app_version=" + appVersion
        meta += " signal=" + String(signal) + " (" + RawCrashReport.signalName(signal) + ")"
        meta += " ts=" + String(timestampSec)
        meta += " thread=" + (mainThread ? "main" : "background")
        meta += " frames=" + String(addresses.count)
        var image = "image: " + imageName + " uuid=" + MetricKitCrashStackFormatter.dottedUUID(imageUUID)
        image += " load 0x" + String(loadAddress, radix: 16)
        image += " size 0x" + String(textSize, radix: 16)
        return [meta, image]
    }

    /// The text `CrashReportTextParser` reads (same shape the handler used to write before the raw record), so the
    /// `app.crash` telemetry event keeps being built from it.
    public func legacyReportText(context: String?, breadcrumbs: [String]) -> String {
        var s = "=== QAUDION CRASH \u{2014} signal " + String(signal)
        s += " (" + RawCrashReport.signalName(signal) + ") ===\n"
        if !fatal.isEmpty { s += "fatal: " + fatal + "\n" }
        s += "stack:\n"
        s += frameLines().joined(separator: "\n")
        if let ctx = context, !ctx.isEmpty { s += "\ncontext: " + ctx }
        if !breadcrumbs.isEmpty { s += "\nbreadcrumbs:\n" + breadcrumbs.joined(separator: "\n") }
        return s
    }
}
