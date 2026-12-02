import XCTest
@testable import QAudionEngine

final class MetricKitCrashStackFormatterTests: XCTestCase {

    private let uuidA = "0123ABCD-4567-89AB-CDEF-0123456789AB"
    private let uuidB = "FEDCBA98-7654-3210-FEDC-BA9876543210"

    /// MetricKit lists a stack outermost first: each frame holds its callee in `subFrames`.
    private func stack(attributed: Bool?, binaries: [(String, String, Int)]) -> [String: Any] {
        var node: [String: Any]?
        for (name, uuid, off) in binaries.reversed() {
            var f: [String: Any] = ["binaryName": name, "binaryUUID": uuid, "offsetIntoBinaryTextSegment": off]
            if let child = node { f["subFrames"] = [child] }
            node = f
        }
        var s: [String: Any] = ["callStackRootFrames": node.map { [$0] } ?? []]
        if let a = attributed { s["threadAttributed"] = a }
        return s
    }

    func test_attributedThreadIsChosenAndReported() {
        let root: [String: Any] = ["callStacks": [
            stack(attributed: false, binaries: [("QAudionApp", uuidA, 10)]),
            stack(attributed: true, binaries: [("QAudionApp", uuidA, 20)]),
        ]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        XCTAssertEqual(lines.first,
                       "[MetricKit] crash threads total=2 attributed=1 attributed_count=1 chosen=1 pick=attributed shown=2")
        // The chosen thread is listed first.
        let threadLines = lines.filter { $0.contains("] thread ") }
        XCTAssertEqual(threadLines, [
            "[MetricKit] thread 1 attr=1 frames=1 shown=1",
            "[MetricKit] thread 0 attr=0 frames=1 shown=1",
        ])
    }

    func test_noAttributedThreadFallsBackToTheFirstAndSaysSo() {
        let root: [String: Any] = ["callStacks": [
            stack(attributed: nil, binaries: [("QAudionApp", uuidA, 10)]),
            stack(attributed: false, binaries: [("QAudionApp", uuidA, 20)]),
        ]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        XCTAssertEqual(lines.first,
                       "[MetricKit] crash threads total=2 attributed=none attributed_count=0 chosen=0 pick=first shown=2")
    }

    func test_innermostFramesComeFirstAndOnlyTheLastFourAreKept() {
        // 20 frames, root is frame 0 with offset 0, leaf is frame 19.
        let bins: [(String, String, Int)] = (0..<20).map { ("QAudionApp", uuidA, $0) }
        let root: [String: Any] = ["callStacks": [stack(attributed: true, binaries: bins)]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        XCTAssertTrue(lines.contains("[MetricKit] thread 0 attr=1 frames=20 shown=4"))
        let frames = lines.filter { $0.hasPrefix("[MetricKit] t0 f") }
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(frames.first, "[MetricKit] t0 f0 QAudionApp + 19")
        XCTAssertEqual(frames.last, "[MetricKit] t0 f3 QAudionApp + 16")
    }

    func test_everyThreadIsListedNotOnlyTheFirstSix() {
        let stacks: [[String: Any]] = (0..<12).map { i in
            stack(attributed: i == 7, binaries: [("QAudionApp", uuidA, i), ("QAudionApp", uuidA, i + 100)])
        }
        let lines = MetricKitCrashStackFormatter.lines(from: ["callStacks": stacks])
        XCTAssertEqual(lines.filter { $0.contains("] thread ") }.count, 12)
        XCTAssertTrue(lines.first!.contains("total=12"))
        XCTAssertTrue(lines.first!.contains("chosen=7"))
        XCTAssertTrue(lines.first!.contains("shown=12"))
        // The chosen thread comes first of the thread lines.
        XCTAssertEqual(lines.first(where: { $0.contains("] thread ") }), "[MetricKit] thread 7 attr=1 frames=2 shown=2")
        XCTAssertTrue(lines.contains("[MetricKit] thread 11 attr=0 frames=2 shown=2"))
        for i in 0..<12 {
            XCTAssertTrue(lines.contains { $0.hasPrefix("[MetricKit] t\(i) f0 ") }, "thread \(i) has its innermost frame")
        }
    }

    func test_theLineBudgetBoundsTheOutputAndKeepsTheChosenThread() {
        let stacks: [[String: Any]] = (0..<400).map { i in
            stack(attributed: i == 399, binaries: (0..<6).map { ("QAudionApp", uuidA, i * 10 + $0) })
        }
        let lines = MetricKitCrashStackFormatter.lines(from: ["callStacks": stacks], maxLines: 60)
        XCTAssertLessThanOrEqual(lines.count, 60)
        XCTAssertTrue(lines.contains { $0.hasPrefix("[MetricKit] thread 399 attr=1 ") }, "the chosen thread is always listed")
        XCTAssertLessThan(lines.filter { $0.contains("] thread ") }.count, 400)
        // The header says how many threads are listed.
        let listed = lines.filter { $0.contains("] thread ") }.count
        XCTAssertTrue(lines.first!.hasSuffix("shown=" + String(listed)))
    }

    func test_aThreadWithNoFramesIsFlagged() {
        let root: [String: Any] = ["callStacks": [
            stack(attributed: true, binaries: [("QAudionApp", uuidA, 1)]),
            stack(attributed: false, binaries: []),
        ]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        XCTAssertTrue(lines.contains("[MetricKit] thread 1 attr=0 frames=0 shown=0 empty=1"))
        XCTAssertTrue(lines.contains("[MetricKit] thread 0 attr=1 frames=1 shown=1"), "a thread with frames carries no flag")
    }

    func test_everyBinaryReferencedByAnyFrameGetsItsUUID() {
        let root: [String: Any] = ["callStacks": [
            stack(attributed: true, binaries: [("QAudionApp", uuidA, 1)]),
            stack(attributed: false, binaries: [("libsystem_kernel.dylib", uuidB, 2)]),
            stack(attributed: false, binaries: [("libdispatch.dylib", "11111111-2222-3333-4444-555555555555", 3)]),
        ]]
        let bins = MetricKitCrashStackFormatter.lines(from: root).filter { $0.hasPrefix("[MetricKit] bin ") }
        XCTAssertEqual(bins.count, 3)
        XCTAssertTrue(bins.contains("[MetricKit] bin libdispatch uuid=11111111.2222.3333.4444.555555555555"))
    }

    func test_exceptionReasonLineWritesNameAndClassOnly() {
        XCTAssertEqual(MetricKitCrashStackFormatter.reasonLine(exceptionName: "NSInvalidArgumentException", className: "NSArray"),
                       "[MetricKit] crash reason exc NSInvalidArgument cls NSArray")
        XCTAssertEqual(MetricKitCrashStackFormatter.reasonLine(exceptionName: "NSRangeException", className: nil),
                       "[MetricKit] crash reason exc NSRange cls ?")
        XCTAssertNil(MetricKitCrashStackFormatter.reasonLine(exceptionName: nil, className: nil))
        let odd = MetricKitCrashStackFormatter.reasonLine(exceptionName: "a b/c", className: "x.y")
        XCTAssertEqual(odd, "[MetricKit] crash reason exc a_b_c cls x_y")
    }

    func test_virtualMemoryRegionLineWritesKindAndRightsWithoutAddresses() {
        let mapped = """
        0x0000000100a00000 is in 100a00000-100a04000
              REGION TYPE                    START - END         [ VSIZE] PRT/MAX SHRMOD  REGION DETAIL
        --->  MALLOC_TINY                 100a00000-100a04000    [  16K] rw-/rwx SM=PRV
        """
        XCTAssertEqual(MetricKitCrashStackFormatter.vmRegionLine(mapped), "[MetricKit] crash vm kind=MALLOC_TINY prot=rw-/rwx")
        let unmapped = "0x0000000000000008 is not in any region.  Bytes before following region: 4294967288\n      UNUSED SPACE AT START"
        XCTAssertEqual(MetricKitCrashStackFormatter.vmRegionLine(unmapped), "[MetricKit] crash vm kind=unmapped prot=-")
        XCTAssertNil(MetricKitCrashStackFormatter.vmRegionLine(nil))
        XCTAssertNil(MetricKitCrashStackFormatter.vmRegionLine(""))
        XCTAssertFalse(MetricKitCrashStackFormatter.vmRegionLine(mapped)!.contains("0x"))
    }

    func test_eachBinaryUUIDIsWrittenOnceAndNeverAsADashedRun() {
        let root: [String: Any] = ["callStacks": [
            stack(attributed: true, binaries: [("QAudionApp", uuidA, 1), ("libsystem_kernel.dylib", uuidB, 2),
                                               ("QAudionApp", uuidA, 3)]),
            stack(attributed: false, binaries: [("QAudionApp", uuidA, 4)]),
        ]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        let bins = lines.filter { $0.hasPrefix("[MetricKit] bin ") }
        XCTAssertEqual(bins.count, 2)
        XCTAssertTrue(bins.contains("[MetricKit] bin QAudionApp uuid=0123ABCD.4567.89AB.CDEF.0123456789AB"))
        XCTAssertTrue(bins.contains("[MetricKit] bin libsystem_kernel uuid=FEDCBA98.7654.3210.FEDC.BA9876543210"))
        for l in lines { XCTAssertFalse(l.contains(uuidA), l) }
    }

    func test_binaryNamesAreCleanedAndCut() {
        XCTAssertEqual(MetricKitCrashStackFormatter.cleanBinaryName("libsystem_kernel.dylib"), "libsystem_kernel")
        XCTAssertEqual(MetricKitCrashStackFormatter.cleanBinaryName("libswift_Concurrency.dylib"), "libswift_Concurren")
        XCTAssertEqual(MetricKitCrashStackFormatter.cleanBinaryName("a b/c"), "a_b_c")
        XCTAssertEqual(MetricKitCrashStackFormatter.cleanBinaryName(""), "?")
    }

    func test_missingFieldsDoNotCrashTheFormatter() {
        let leaf: [String: Any] = ["binaryName": "QAudionApp"]
        let top: [String: Any] = ["subFrames": [leaf]]
        let first: [String: Any] = ["callStackRootFrames": [top]]
        let empty: [String: Any] = [:]
        let root: [String: Any] = ["callStacks": [first, empty]]
        let lines = MetricKitCrashStackFormatter.lines(from: root)
        XCTAssertTrue(lines.contains("[MetricKit] t0 f0 QAudionApp + -1"))
        XCTAssertTrue(lines.contains("[MetricKit] t0 f1 ? + -1"))
        XCTAssertTrue(lines.contains("[MetricKit] bin ? uuid=?"))
        XCTAssertTrue(lines.contains("[MetricKit] thread 1 attr=0 frames=0 shown=0 empty=1"))
        XCTAssertEqual(MetricKitCrashStackFormatter.lines(from: [:]), [])
    }
}
