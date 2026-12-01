import XCTest
@testable import QAudionEngine

final class RawCrashReportTests: XCTestCase {

    /// Byte for byte what `CrashRawCapture` writes: the preamble from `RawCrashReport.preamble`, then the lines the
    /// signal handler appends.
    private func record(signal: Int32 = 10, main: Bool = false, addresses: [UInt64], fatal: String? = nil) -> String {
        var s = RawCrashReport.preamble(appVersion: "1.0.1275", imageName: "QAudionApp",
                                        imageUUID: "0123ABCD-4567-89AB-CDEF-0123456789AB",
                                        loadAddress: 0x1_0000_0000, textSize: 0x40_0000)
        s += "sig=" + String(signal) + "\n"
        s += "ts=1762543457\n"
        s += "main=" + (main ? "1" : "0") + "\n"
        s += "bt=" + String(addresses.count) + "\n"
        for a in addresses { s += "0x" + RawCrashReport.hex16(a) + "\n" }
        if let f = fatal { s += "fatal=" + f + "\n" }
        return s
    }

    private let kernel = RawCrashReport.Image(
        name: "libsystem_kernel.dylib", uuid: "FEDCBA98-7654-3210-FEDC-BA9876543210", load: 0x1_8000_0000, size: 0x10_0000)
    private let dispatch = RawCrashReport.Image(
        name: "libdispatch.dylib", uuid: "11111111-2222-3333-4444-555555555555", load: 0x1_8100_0000, size: 0x8_0000)

    /// A record as the handler writes it when the image table and the thread are known.
    private func recordWithImages(addresses: [UInt64], tid: UInt64 = 4_915_221, tname: String = "main",
                                  fatal: String? = nil) -> String {
        var s = RawCrashReport.preamble(appVersion: "1.0.1275", imageName: "QAudionApp",
                                        imageUUID: "0123ABCD-4567-89AB-CDEF-0123456789AB",
                                        loadAddress: 0x1_0000_0000, textSize: 0x40_0000, images: [kernel, dispatch])
        s += "sig=10\nts=1762543457\nmain=0\n"
        s += "tid=" + String(tid) + "\ntname=" + tname + "\n"
        s += "bt=" + String(addresses.count) + "\n"
        for a in addresses { s += "0x" + RawCrashReport.hex16(a) + "\n" }
        if let f = fatal { s += "fatal=" + f + "\n" }
        return s
    }

    func test_preambleListsTheOtherLoadedImages() {
        let p = RawCrashReport.preamble(appVersion: "1.0.1275", imageName: "QAudionApp",
                                        imageUUID: "0123abcd-4567-89ab-cdef-0123456789ab",
                                        loadAddress: 0x1_0000_0000, textSize: 0x40_0000, images: [kernel])
        XCTAssertEqual(p, [
            "QACRASH1",
            "ver=1.0.1275",
            "img=QAudionApp uuid=0123ABCD.4567.89AB.CDEF.0123456789AB load=0x0000000100000000 size=0x0000000000400000",
            "lib=libsystem_kernel.dylib uuid=FEDCBA98.7654.3210.FEDC.BA9876543210 load=0x0000000180000000 size=0x0000000000100000",
            "",
        ].joined(separator: "\n"))
    }

    func test_parseReadsTheImageTableAndTheFaultingThread() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(recordWithImages(addresses: [0x1_0000_1000], tid: 777, tname: "com.apple.main")))
        XCTAssertEqual(r.images.count, 2)
        XCTAssertEqual(r.images[0].name, "libsystem_kernel.dylib")
        XCTAssertEqual(r.images[0].uuid, "FEDCBA98.7654.3210.FEDC.BA9876543210")
        XCTAssertEqual(r.images[0].load, 0x1_8000_0000)
        XCTAssertEqual(r.images[0].size, 0x10_0000)
        XCTAssertEqual(r.threadId, 777)
        XCTAssertEqual(r.threadName, "com.apple.main")
        // A record of an older build has neither: it still parses.
        let old = try XCTUnwrap(RawCrashReport.parse(record(addresses: [0x1_0000_1000])))
        XCTAssertTrue(old.images.isEmpty)
        XCTAssertEqual(old.threadId, 0)
        XCTAssertEqual(old.threadName, "")
        // A name written as "-" is no name.
        let none = try XCTUnwrap(RawCrashReport.parse(recordWithImages(addresses: [], tname: "-")))
        XCTAssertEqual(none.threadName, "")
    }

    func test_resolveFindsTheMainBinaryFirstThenTheOtherImages() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(recordWithImages(addresses: [])))
        XCTAssertEqual(r.resolve(0x1_0000_1000)?.name, "QAudionApp")
        XCTAssertEqual(r.resolve(0x1_0000_1000)?.offset, 4096)
        XCTAssertEqual(r.resolve(0x1_8000_0010)?.name, "libsystem_kernel.dylib")
        XCTAssertEqual(r.resolve(0x1_8000_0010)?.offset, 16)
        XCTAssertEqual(r.resolve(0x1_8100_0000)?.name, "libdispatch.dylib")
        XCTAssertEqual(r.resolve(0x1_8100_0000)?.uuid, "11111111.2222.3333.4444.555555555555")
        XCTAssertNil(r.resolve(0x1_8010_0000), "the first byte after an image is in no image")
        XCTAssertNil(r.resolve(0x7_0000_0000))
        XCTAssertNil(r.resolve(0))
    }

    func test_logLinesNameEveryFrameAndWriteNoHexadecimalAddress() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(recordWithImages(
            addresses: [0x1_8000_0010, 0x1_0000_1000, 0x1_8100_0020, 0x7_0000_0000, 0x1_0000_2000])))
        let lines = r.logLines(context: nil)
        XCTAssertEqual(lines.first, "[Crash] begin")
        XCTAssertEqual(lines.last, "[Crash] end")
        XCTAssertTrue(lines.contains("[Crash] fr 0 libsystem_kernel + 16"))
        XCTAssertTrue(lines.contains("[Crash] fr 1 QAudionApp + 4096"))
        XCTAssertTrue(lines.contains("[Crash] fr 2 libdispatch + 32"))
        XCTAssertTrue(lines.contains("[Crash] fr 3 ?"))
        XCTAssertTrue(lines.contains("[Crash] fr 4 QAudionApp + 8192"))
        // One image line per image a frame falls in, in the order of first use, with the build id of that image.
        let imgs = lines.filter { $0.hasPrefix("[Crash] img ") }
        XCTAssertEqual(imgs, [
            "[Crash] img libsystem_kernel uuid=FEDCBA98.7654.3210.FEDC.BA9876543210",
            "[Crash] img QAudionApp uuid=0123ABCD.4567.89AB.CDEF.0123456789AB",
            "[Crash] img libdispatch uuid=11111111.2222.3333.4444.555555555555",
        ])
        for line in lines {
            XCTAssertTrue(line.hasPrefix("[Crash] "), line)
            XCTAssertFalse(line.contains("0x"), "no hexadecimal address: " + line)
        }
    }

    func test_logLinesCarryTheThreadTheFatalPlaceAndTheCallContext() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(recordWithImages(
            addresses: [0x1_0000_1000], tid: 4_915_221, tname: "com.apple.main-thread-x",
            fatal: "/Users/build/QAudionApp/Views/ChatDetailScreen.swift:145: Fatal error: Index out of range")))
        let lines = r.logLines(context: "in_call=1 native=1 call8=abcd1234 phase=media")
        XCTAssertEqual(lines[1], "[Crash] rec app_ver=1.0.1275 sig=10 name=SIGBUS main=0 tid=4915221 "
                       + "tname=com.apple.main-thre ts=1762543457 frames=1")
        XCTAssertTrue(lines.contains("[Crash] fatal at=ChatDetailScreen.swift:145 why=index"))
        XCTAssertTrue(lines.contains("[Crash] ctx in_call=1 native=1 call8=abcd1234 phase=media"))
        XCTAssertFalse(lines.joined(separator: "\n").contains("/Users"), "no path")
        XCTAssertFalse(lines.joined(separator: "\n").contains("Fatal error"), "no message of the runtime")
    }

    func test_aContextOfAnotherShapeIsNotWritten() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(recordWithImages(addresses: [0x1_0000_1000])))
        for context in ["in_call=1 native=1 call8=abcd1234 phase=media user=alice", "hello", "", "in_call=2 native=1 phase=media"] {
            XCTAssertFalse(r.logLines(context: context).contains { $0.hasPrefix("[Crash] ctx") }, context)
        }
        XCTAssertFalse(r.logLines(context: nil).contains { $0.hasPrefix("[Crash] ctx") })
        XCTAssertTrue(r.logLines(context: "in_call=1 native=0 role=caller call8=91fe5cf7 phase=pc").contains {
            $0 == "[Crash] ctx in_call=1 native=0 role=caller call8=91fe5cf7 phase=pc"
        })
    }

    func test_aRecordWithoutThreadOrFatalGetsNeutralValues() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(record(signal: 6, main: true, addresses: [0x1_0000_1000])))
        let lines = r.logLines(context: nil)
        XCTAssertEqual(lines[1], "[Crash] rec app_ver=1.0.1275 sig=6 name=SIGABRT main=1 tid=0 tname=- ts=1762543457 frames=1")
        XCTAssertFalse(lines.contains { $0.hasPrefix("[Crash] fatal") })
    }

    func test_fatalPlaceAndKind() {
        XCTAssertEqual(RawCrashReport.fatalLocation("/a/b/File.swift:12: Fatal error: x"), "File.swift:12")
        XCTAssertEqual(RawCrashReport.fatalLocation("Fatal error: no position"), "-")
        XCTAssertEqual(RawCrashReport.fatalLocation("/a/b/c d/Some File.swift:7: x"), "File.swift:7")
        XCTAssertEqual(RawCrashReport.fatalLocation("/a/ThisIsAVeryLongFileNameThatGoesOn.swift:3: x"), "ThisIsAVeryLongFile.swift:3")
        XCTAssertEqual(RawCrashReport.fatalLocation("x.swift:12345678: y"), "x.swift:123456")
        XCTAssertEqual(RawCrashReport.fatalKind("Fatal error: Index out of range"), "index")
        XCTAssertEqual(RawCrashReport.fatalKind("Fatal error: Unexpectedly found nil while unwrapping an Optional value"), "nil")
        XCTAssertEqual(RawCrashReport.fatalKind("Duplicate values for key: 'abc'"), "dupkey")
        XCTAssertEqual(RawCrashReport.fatalKind("Arithmetic operation overflow"), "overflow")
        XCTAssertEqual(RawCrashReport.fatalKind("could not cast value"), "cast")
        XCTAssertEqual(RawCrashReport.fatalKind("Precondition failed"), "precond")
        XCTAssertEqual(RawCrashReport.fatalKind("anything else"), "other")
    }

    func test_threadNamesAreCleanedAndCut() {
        XCTAssertEqual(RawCrashReport.threadNameToken(""), "-")
        XCTAssertEqual(RawCrashReport.threadNameToken("a b=c"), "a_b_c")
        XCTAssertEqual(RawCrashReport.threadNameToken("com.apple.root.user-initiated-qos"), "com.apple.root.user")
        XCTAssertEqual(RawCrashReport.threadNameToken("com.apple.root.user-initiated-qos").count, 19)
    }

    func test_preambleShape() {
        let p = RawCrashReport.preamble(appVersion: "1.0.1275", imageName: "QAudionApp",
                                        imageUUID: "0123abcd-4567-89ab-cdef-0123456789ab",
                                        loadAddress: 0x1_0000_0000, textSize: 0x40_0000)
        XCTAssertEqual(p, [
            "QACRASH1",
            "ver=1.0.1275",
            "img=QAudionApp uuid=0123ABCD.4567.89AB.CDEF.0123456789AB load=0x0000000100000000 size=0x0000000000400000",
            "",
        ].joined(separator: "\n"))
    }

    func test_parseRoundTrip() throws {
        let text = record(addresses: [0x1_0000_1000, 0x1_8000_0000, 0x1_003F_FFFF, 0x1_0040_0000], fatal: "boom")
        let r = try XCTUnwrap(RawCrashReport.parse(text))
        XCTAssertEqual(r.appVersion, "1.0.1275")
        XCTAssertEqual(r.imageName, "QAudionApp")
        XCTAssertEqual(r.imageUUID, "0123ABCD.4567.89AB.CDEF.0123456789AB")
        XCTAssertEqual(r.loadAddress, 0x1_0000_0000)
        XCTAssertEqual(r.textSize, 0x40_0000)
        XCTAssertEqual(r.signal, 10)
        XCTAssertEqual(r.timestampSec, 1762543457)
        XCTAssertFalse(r.mainThread)
        XCTAssertEqual(r.addresses.count, 4)
        XCTAssertEqual(r.fatal, "boom")
    }

    func test_framesInsideTheMainBinaryGetAnOffsetOthersKeepTheAddress() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(
            record(addresses: [0x1_0000_1000, 0x1_8000_0000, 0x1_003F_FFFF, 0x1_0040_0000])))
        XCTAssertEqual(r.frameLines(), [
            "0   QAudionApp   0x0000000100001000 QAudionApp + 4096",
            "1   ?   0x0000000180000000",
            "2   QAudionApp   0x00000001003fffff QAudionApp + 4194303",
            "3   ?   0x0000000100400000",
        ])
    }

    func test_frameLinesMatchTheShapeTheSymbolicatorKeysOn() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(record(addresses: [0x1_0000_1000])))
        // scripts/symbolicate.py: `(\d+)\s+QAudionApp\s+0x<hex>\s+QAudionApp\s*\+\s*(\d+)`
        let line = r.frameLines()[0]
        let rx = try NSRegularExpression(pattern: #"(\d+)\s+QAudionApp\s+0x([0-9a-fA-F]+)\s+QAudionApp\s*\+\s*(\d+)"#)
        XCTAssertNotNil(rx.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)))
    }

    func test_legacyTextFeedsTheExistingParser() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(
            record(signal: 11, addresses: [0x1_0000_1000, 0x1_8000_0000], fatal: "Fatal error: x")))
        let text = r.legacyReportText(context: "in_call=1 phase=active", breadcrumbs: [])
        let parsed = try XCTUnwrap(CrashReportTextParser.parse(text))
        XCTAssertEqual(parsed.crashKind, "signal")
        XCTAssertEqual(parsed.name, "SIGSEGV")
        XCTAssertEqual(parsed.reason, "Fatal error: x")
        XCTAssertEqual(parsed.stackLines.count, 2)
        XCTAssertEqual(parsed.callContext, "in_call=1 phase=active")
        XCTAssertTrue(parsed.breadcrumbLines.isEmpty)
    }

    func test_legacyTextWithoutContextOrFatal() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(record(signal: 10, addresses: [0x1_0000_1000])))
        let parsed = try XCTUnwrap(CrashReportTextParser.parse(r.legacyReportText(context: nil, breadcrumbs: [])))
        XCTAssertEqual(parsed.name, "SIGBUS")
        XCTAssertEqual(parsed.reason, "")
        XCTAssertNil(parsed.callContext)
    }

    func test_aRecordCutShortStillParses() throws {
        // The handler died after the signal line and the first address.
        var text = RawCrashReport.preamble(appVersion: "1.0.1275", imageName: "QAudionApp",
                                           imageUUID: "0123ABCD-4567-89AB-CDEF-0123456789AB",
                                           loadAddress: 0x1_0000_0000, textSize: 0x40_0000)
        text += "sig=10\nts=1762543457\nmain=1\nbt=9\n0x0000000100001000\n0x00000001000"
        let r = try XCTUnwrap(RawCrashReport.parse(text))
        XCTAssertEqual(r.signal, 10)
        XCTAssertTrue(r.mainThread)
        XCTAssertEqual(r.addresses.first, 0x1_0000_1000)
    }

    func test_foreignOrEmptyTextIsRejected() {
        XCTAssertNil(RawCrashReport.parse(""))
        XCTAssertNil(RawCrashReport.parse("hello\nsig=10\n"))
        // The magic alone, no signal line: nothing to report.
        XCTAssertNil(RawCrashReport.parse("QACRASH1\nver=1.0.1\n"))
    }

    func test_addressesAreCappedAndSignalNamesMapped() throws {
        var text = "QACRASH1\nsig=6\n"
        for i in 0..<200 { text += "0x" + RawCrashReport.hex16(UInt64(i)) + "\n" }
        let r = try XCTUnwrap(RawCrashReport.parse(text))
        XCTAssertEqual(r.addresses.count, RawCrashReport.maxAddresses)
        XCTAssertEqual(RawCrashReport.signalName(6), "SIGABRT")
        XCTAssertEqual(RawCrashReport.signalName(10), "SIGBUS")
        XCTAssertEqual(RawCrashReport.signalName(999), "SIG?")
    }

    func test_summaryLinesCarryBuildBinaryAndThread() throws {
        let r = try XCTUnwrap(RawCrashReport.parse(record(main: true, addresses: [0x1_0000_1000])))
        XCTAssertEqual(r.summaryLines(), [
            "app_version=1.0.1275 signal=10 (SIGBUS) ts=1762543457 thread=main frames=1",
            "image: QAudionApp uuid=0123ABCD.4567.89AB.CDEF.0123456789AB load 0x100000000 size 0x400000",
        ])
    }
}
