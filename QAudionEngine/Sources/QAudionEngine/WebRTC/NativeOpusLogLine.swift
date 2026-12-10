import Foundation

/// The native Opus self-report lines of the WebRTC build, in the shape the logging callback delivers them (on iOS
/// behind a `(file.cc:NNNN): ` source prefix):
///
/// - `Q-AUDION opus-enc lib=libopus 1.6.1 arch=4 kernel=dotprod` (`opus_interface.cc`): one per encoder, i.e. per call;
/// - `Q-AUDION opus-dec deep_plc_compiled=1 osce_compiled=1 codec_plc=1 complexity=7 lib=libopus 1.6.1 arch=4
///   kernel=dotprod` (`audio_decoder_opus.cc`): once per process, by the first decoder;
/// - `Q-AUDION opus-plp sw3=1 reports=12 hint_changes=3 hint_pct=0 min_loss_pct=10 silk=190 hybrid=10 celt=0
///   lbrr_silk=40 lbrr_hybrid=0 lbrr_celt=0` (`audio_encoder_opus.cc`): one per encoder, when it is destroyed.
///
/// `arch` is the run-time choice libopus made (arm64: 0 c, 1 edsp, 2 media, 3 neon, 4 dotprod) and `kernel` its name.
/// Peer-controlled text reaches other native log lines, so a line is accepted only if it is exactly one of these
/// shapes (closed words, small numbers, nothing after it) and, when a source prefix is present, it names the one file
/// that prints it. The accepted line is returned in a short form without the prefix: the keys are abbreviated so that
/// no word of it is as long as the 12 characters the log shipper's residual tripwire looks for, and the shipper
/// (`scripts/ship-ios-logs.py`, `_RE_OPUSINFO_FULL`) lets exactly these shapes through.
///
///     opusinfo enc v=1.6.1 arch=4 k=dotprod
///     opusinfo dec dp=1 os=1 pl=1 cx=7 v=1.6.1 arch=4 k=dotprod
///     opusinfo plp sw3=1 rep=12 hc=3 hp=0 mlp=10 silk=190 hyb=10 celt=0 ls=40 lh=0 lc=0
enum NativeOpusLogLine {

    private static let encFile = "opus_interface.cc"
    private static let decFile = "audio_decoder_opus.cc"
    private static let plpFile = "audio_encoder_opus.cc"

    private static let sourcePrefix: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\(([A-Za-z0-9_./-]+):[0-9]{1,6}\): "#)

    private static let kernel = #"(c|edsp|media|neon|dotprod|sse|sse2|sse4\.1|avx2|unknown)"#
    private static let runtime = #"lib=libopus ([0-9]{1,2}\.[0-9]{1,2}\.[0-9]{1,2}) arch=(-?[0-9]) kernel="# + kernel

    private static let encShape: NSRegularExpression? = try? NSRegularExpression(
        pattern: "^Q-AUDION opus-enc " + runtime + "$")

    private static let decShape: NSRegularExpression? = try? NSRegularExpression(
        pattern: "^Q-AUDION opus-dec deep_plc_compiled=([01]) osce_compiled=([01]) codec_plc=([01]) "
            + "complexity=([0-9]{1,2}) " + runtime + "$")

    private static let plpShape: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^Q-AUDION opus-plp sw3=([01]) reports=([0-9]{1,9}) hint_changes=([0-9]{1,9}) "#
            + #"hint_pct=(-?[0-9]{1,3}) min_loss_pct=([0-9]{1,3}) silk=([0-9]{1,9}) hybrid=([0-9]{1,9}) "#
            + #"celt=([0-9]{1,9}) lbrr_silk=([0-9]{1,9}) lbrr_hybrid=([0-9]{1,9}) lbrr_celt=([0-9]{1,9})$"#)

    /// The short form of a native Opus line, or nil when the message is not exactly one of the three lines from the
    /// file that prints it.
    static func normalized(_ message: String) -> String? {
        var line = message
        // Dropped on the scalar view: "\r\n" is a single Character, so hasSuffix/removeLast(2) misjudge it.
        var scalars = line.unicodeScalars
        if scalars.last == "\n" {
            scalars.removeLast()
            if scalars.last == "\r" { scalars.removeLast() }
            line = String(scalars)
        }
        guard line.utf16.count <= 240, let sourcePrefix else { return nil }
        var file: Substring?
        var rest = Substring(line)
        let whole = NSRange(location: 0, length: line.utf16.count)
        if let m = sourcePrefix.firstMatch(in: line, options: [], range: whole),
           let fileRange = Range(m.range(at: 1), in: line),
           let all = Range(m.range, in: line) {
            file = line[fileRange]
            rest = line[all.upperBound...]
        }
        let body = String(rest)

        func fromFile(_ name: String) -> Bool {
            guard let file else { return true }
            return file == name || file.hasSuffix("/" + name)
        }
        func groups(_ rx: NSRegularExpression?) -> [String]? {
            guard let rx else { return nil }
            let r = NSRange(location: 0, length: body.utf16.count)
            guard let hit = rx.firstMatch(in: body, options: [], range: r), hit.range == r else { return nil }
            return (1..<hit.numberOfRanges).compactMap { i in
                Range(hit.range(at: i), in: body).map { String(body[$0]) }
            }
        }

        if fromFile(encFile), let g = groups(encShape), g.count == 3 {
            return "opusinfo enc v=\(g[0]) arch=\(g[1]) k=\(g[2])"
        }
        if fromFile(decFile), let g = groups(decShape), g.count == 7 {
            return "opusinfo dec dp=\(g[0]) os=\(g[1]) pl=\(g[2]) cx=\(g[3]) v=\(g[4]) arch=\(g[5]) k=\(g[6])"
        }
        if fromFile(plpFile), let g = groups(plpShape), g.count == 11 {
            return "opusinfo plp sw3=\(g[0]) rep=\(g[1]) hc=\(g[2]) hp=\(g[3]) mlp=\(g[4]) silk=\(g[5]) hyb=\(g[6]) "
                + "celt=\(g[7]) ls=\(g[8]) lh=\(g[9]) lc=\(g[10])"
        }
        return nil
    }
}
