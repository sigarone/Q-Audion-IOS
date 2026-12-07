import XCTest
@testable import QAudionEngine

/// The two rules of the stdout/stderr tee for the media library's lines: its direct stderr copies are dropped by
/// shape, its warnings and errors come back behind a mark and are recorded unchanged.
final class NativeLogLinesTests: XCTestCase {

    func testTheDirectCopyShape() {
        for line in [
            "(audio_device_ios.mm:812): Possible playout audio glitch detected.",
            "(RTCLogging.mm:33): (RTCRtpSender.mm:112 -[RTCRtpSender initWithFactory:nativeRtpSender:]): created sender",
            "(network.cc:1042): Skip interface because of not IFF_RUNNING: x",
            "(connection.cc:7): Conn[a:b]",
            "(webrtc_voice_engine.cc:1): x",
            "(a.h:1): x",
            "(some-file+ext.name.cpp:99999): x",
        ] {
            XCTAssertTrue(NativeLogLines.isDirectCopy(line), line)
        }
    }

    func testLinesOfTheAppAndOfOtherLibrariesAreNotTheShape() {
        for line in [
            "",
            "(",
            "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0",
            "audiosrtp tx=1",
            "(audio_device_ios.mm:812) no colon after the bracket",
            "(audio_device_ios.mm:): no line number",
            "(audio_device_ios.mm:12a): digits only",
            "(audio_device_ios.mm:12):no space",
            "(audio device.mm:12): a space in the name",
            "(Source.swift:12): another extension",
            "(noextension:12): x",
            "(.mm:12): no name",
            " (audio_device_ios.mm:812): not at the start",
            "2026-01-01 10:00:00.000 App[1:2] [W:runtime:, helper.cc:78 Check] text",
            "senderId: audio0",
            "}",
            NativeLogLines.forwardMark + "(audio_device_ios.mm:812): marked",
            "(" + String(repeating: "a", count: 200) + ".cc:1): a head longer than the scan",
        ] {
            XCTAssertFalse(NativeLogLines.isDirectCopy(line), line)
        }
    }

    func testAWarningComesBackUnchangedBehindTheMark() throws {
        let message = "(audio_device_ios.mm:812): Possible playout audio glitch detected.\n"
        let printed = try XCTUnwrap(NativeLogLines.marked(message))
        XCTAssertFalse(printed.hasSuffix("\n"), "print adds the line feed")
        XCTAssertFalse(NativeLogLines.isDirectCopy(printed), "the marked line is not dropped")
        XCTAssertEqual(NativeLogLines.forwarded(printed), "(audio_device_ios.mm:812): Possible playout audio glitch detected.")
        XCTAssertNil(NativeLogLines.forwarded("(audio_device_ios.mm:812): direct copy"))
        XCTAssertNil(NativeLogLines.forwarded("[Call] cpu=1"))
    }

    func testEmptyMessagesAreNotPrinted() {
        XCTAssertNil(NativeLogLines.marked(""))
        XCTAssertNil(NativeLogLines.marked("\n"))
        XCTAssertNil(NativeLogLines.marked("\r\n\n"))
        XCTAssertEqual(NativeLogLines.marked("a\n\n"), NativeLogLines.forwardMark + "a")
        XCTAssertEqual(NativeLogLines.marked("a\nb\n"), NativeLogLines.forwardMark + "a\nb")
    }

    /// What the tee does with a stream that holds a direct INFO copy, a direct warning copy and the marked warning:
    /// only the warning is recorded, once.
    func testTheStreamKeepsWarningsOnceAndNoInfoLine() {
        let stream = [
            "(RTCRtpSender.mm:112): created sender",
            "(audio_device_ios.mm:812): Possible playout audio glitch detected.",
            NativeLogLines.forwardMark + "(audio_device_ios.mm:812): Possible playout audio glitch detected.",
            "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0",
        ]
        var recorded: [String] = []
        for var line in stream {
            if let original = NativeLogLines.forwarded(line) {
                line = original
            } else if NativeLogLines.isDirectCopy(line) {
                continue
            }
            recorded.append(line)
        }
        XCTAssertEqual(recorded, [
            "(audio_device_ios.mm:812): Possible playout audio glitch detected.",
            "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0",
        ])
    }
}
