import XCTest
@testable import QAudionEngine

final class NativeOpusLogLineTests: XCTestCase {
    private let enc = "Q-AUDION opus-enc lib=libopus 1.6.1 arch=4 kernel=dotprod"
    private let dec = "Q-AUDION opus-dec deep_plc_compiled=1 osce_compiled=1 codec_plc=1 complexity=7 "
        + "lib=libopus 1.6.1 arch=4 kernel=dotprod"
    private let plp = "Q-AUDION opus-plp sw3=1 reports=12 hint_changes=3 hint_pct=0 min_loss_pct=10 "
        + "silk=190 hybrid=10 celt=0 lbrr_silk=40 lbrr_hybrid=0 lbrr_celt=0"

    func testEncoderLineIsShortenedWithAndWithoutSourcePrefix() {
        let want = "opusinfo enc v=1.6.1 arch=4 k=dotprod"
        XCTAssertEqual(NativeOpusLogLine.normalized(enc), want)
        XCTAssertEqual(NativeOpusLogLine.normalized("(opus_interface.cc:130): " + enc), want)
        XCTAssertEqual(NativeOpusLogLine.normalized("(modules/audio_coding/codecs/opus/opus_interface.cc:130): " + enc + "\n"), want)
        XCTAssertEqual(NativeOpusLogLine.normalized(enc.replacingOccurrences(of: "arch=4 kernel=dotprod", with: "arch=3 kernel=neon")),
                       "opusinfo enc v=1.6.1 arch=3 k=neon")
        XCTAssertEqual(NativeOpusLogLine.normalized(enc.replacingOccurrences(of: "arch=4 kernel=dotprod", with: "arch=-1 kernel=unknown")),
                       "opusinfo enc v=1.6.1 arch=-1 k=unknown")
    }

    func testDecoderLineIsShortened() {
        XCTAssertEqual(NativeOpusLogLine.normalized("(audio_decoder_opus.cc:72): " + dec),
                       "opusinfo dec dp=1 os=1 pl=1 cx=7 v=1.6.1 arch=4 k=dotprod")
        XCTAssertEqual(NativeOpusLogLine.normalized(dec.replacingOccurrences(of: "codec_plc=1", with: "codec_plc=0")),
                       "opusinfo dec dp=1 os=1 pl=0 cx=7 v=1.6.1 arch=4 k=dotprod")
    }

    func testLossProtectionSummaryIsShortened() {
        XCTAssertEqual(NativeOpusLogLine.normalized("(audio_encoder_opus.cc:480): " + plp),
                       "opusinfo plp sw3=1 rep=12 hc=3 hp=0 mlp=10 silk=190 hyb=10 celt=0 ls=40 lh=0 lc=0")
        XCTAssertEqual(NativeOpusLogLine.normalized(plp.replacingOccurrences(of: "hint_pct=0", with: "hint_pct=-1")),
                       "opusinfo plp sw3=1 rep=12 hc=3 hp=-1 mlp=10 silk=190 hyb=10 celt=0 ls=40 lh=0 lc=0")
    }

    func testEachLineIsOnlyAcceptedFromItsOwnFile() {
        XCTAssertNil(NativeOpusLogLine.normalized("(audio_decoder_opus.cc:1): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(opus_interface.cc:1): " + dec))
        XCTAssertNil(NativeOpusLogLine.normalized("(opus_interface.cc:1): " + plp))
        XCTAssertNil(NativeOpusLogLine.normalized("(port.cc:1234): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(my_opus_interface.cc:1): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(opus_interface.cc.evil:1): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(opus_interface.cc:12a): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(turn_port.cc:5): remote note (opus_interface.cc:1): " + enc))
        XCTAssertNil(NativeOpusLogLine.normalized("(opus_interface.cc:1): (opus_interface.cc:1): " + enc))
    }

    func testForgedAndOtherOpusLinesAreRejected() {
        let rejected: [String] = [
            enc + " extra=1",
            enc + " ",
            enc + "\n" + enc,
            "peer said: " + enc,
            " " + enc,
            enc.replacingOccurrences(of: "dotprod", with: "someone@example.com"),
            enc.replacingOccurrences(of: "libopus 1.6.1", with: "libopus unknown"),
            enc.replacingOccurrences(of: "libopus 1.6.1", with: "libopus 1.6.1 beta"),
            enc.replacingOccurrences(of: "1.6.1", with: "1.6.100"),
            enc.replacingOccurrences(of: "arch=4", with: "arch=44"),
            enc.replacingOccurrences(of: "Q-AUDION", with: "Q-AUDIONX"),
            dec.replacingOccurrences(of: "complexity=7", with: "complexity=777"),
            dec + " k=1",
            plp.replacingOccurrences(of: "sw3=1", with: "sw3=2"),
            plp.replacingOccurrences(of: "reports=12", with: "reports=-1"),
            plp + " lbrr_extra=1",
            // The other two opus-enc lines of the native code are not this line.
            "Q-AUDION opus-enc complexity=9 min_loss_pct=10 max_rate_hz=16000",
            "Q-AUDION opus-enc tx_mode=1 tx_bw=3 bytes=240 max_rate_hz=16000",
            "Q-AUDION dtls v=0304 cipher=1302 srtp=0008 group=11ec level=3 pqc_req=1 ok=1",
            "Q-AUDION opus-enc lib=libopus 1.6.1 arch=4 kernel=dotprod " + String(repeating: "a", count: 300),
            "",
        ]
        for f in rejected {
            XCTAssertNil(NativeOpusLogLine.normalized(f), "must reject: \(f)")
        }
    }

    func testShortLinesHaveNoLongWords() {
        for raw in [enc, dec, plp] {
            let short = NativeOpusLogLine.normalized(raw)!
            XCTAssertTrue(short.hasPrefix("opusinfo "), short)
            // No word of the short form is as long as the 12 characters the shipper's residual tripwire looks for.
            for word in short.split(separator: " ") {
                XCTAssertLessThan(word.count, 12, "\(word) in \(short)")
            }
        }
    }
}
