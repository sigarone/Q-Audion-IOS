import XCTest
@testable import QAudionEngine

final class EarbudGattFramingTests: XCTestCase {

    // MARK: - Peer models

    private struct KeyImportPeer {
        enum Refusal: Error, Equatable { case invalidPdu, invalidAttributeLen, invalidOffset }

        private var buf = [UInt8](repeating: 0, count: 1668)
        private var received = 0
        private var popStaged = false
        private(set) var imported: [UInt8]?
        private(set) var importedWithPop: Bool?

        mutating func write(_ frame: Data) throws {
            let p = [UInt8](frame)
            if p.count < 3 { throw Refusal.invalidPdu }
            let foff = (Int(p[0]) << 8) | Int(p[1])
            let data = Array(p[2...])
            if foff == 0xFFFF {
                if data.count != 80 { throw Refusal.invalidAttributeLen }
                popStaged = true
                return
            }
            if foff + data.count > 1668 { throw Refusal.invalidAttributeLen }
            if foff == 0 {
                buf = [UInt8](repeating: 0, count: 1668)
                received = 0
            } else if foff > received {
                throw Refusal.invalidOffset
            }
            buf.replaceSubrange(foff..<(foff + data.count), with: data)
            if foff + data.count > received { received = foff + data.count }
            if received == 1668 {
                imported = buf
                importedWithPop = popStaged
                popStaged = false
                buf = [UInt8](repeating: 0, count: 1668)
                received = 0
            }
        }
    }

    private struct PairBeginPeer {
        enum Refusal: Error, Equatable { case invalidAttributeLen, invalidOffset }

        private var buf = [UInt8](repeating: 0, count: 1632)
        private var received = 0
        private(set) var accepted: [UInt8]?

        mutating func write(_ frame: Data) throws {
            let p = [UInt8](frame)
            if p.count < 3 { throw Refusal.invalidAttributeLen }
            let fragOff = Int(p[0]) | (Int(p[1]) << 8)                         // LITTLE-endian
            let dataLen = p.count - 2
            if fragOff + dataLen > 1632 { throw Refusal.invalidOffset }
            buf.replaceSubrange(fragOff..<(fragOff + dataLen), with: p[2...])
            if fragOff + dataLen > received { received = fragOff + dataLen }
            if received == 1632 {
                accepted = buf
                buf = [UInt8](repeating: 0, count: 1632)
                received = 0
            }
        }
    }

    // MARK: - Fixtures

    private let pkg = Data((0..<1668).map { UInt8(($0 * 7 + 3) & 0xFF) })
    /// 0xFFFF sentinel + 80 distinguishable bytes: the frame EarbudAckPopRelay builds, 82 B.
    private let popInputs = Data([0xFF, 0xFF] + (0..<80).map { UInt8(0xA0 + $0 % 64) })

    // MARK: - KEY_IMPORT (c3)

    func testPopInputsFixtureIsTheExpectedSize() {
        XCTAssertEqual(popInputs.count, EarbudGattConstants.KEYIMPORT_POP_FRAME_LEN)
        XCTAssertEqual(pkg.count, EarbudGattConstants.KEYIMPORT_PKG_LEN)
    }

    func testKeyImportPlanWritesPopInputsFirstThenBigEndianFragments() throws {
        // ATT MTU 185 -> 182 bytes per write, 180 of package in each fragment.
        let frames = try XCTUnwrap(
            EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: popInputs, maxWriteLength: 182))

        XCTAssertEqual(frames[0], popInputs, "the PoP-INPUTS frame goes out first, unchanged")
        XCTAssertEqual(Array(frames.dropFirst()), EarbudKeyImportFragmenter.fragment(pkg, mtuPayload: 180),
                       "the package follows as the engine's big-endian contiguous fragments")
        XCTAssertEqual(frames.count, 1 + 10, "1668 B in fragments of 180 B is 10 frames")
        // The second fragment starts at byte 180 = 0x00B4: big-endian is 00 B4 (little-endian would be
        // B4 00), the third at 360 = 0x0168 is 01 68.
        XCTAssertEqual(Array(frames[2].prefix(2)), [0x00, 0xB4])
        XCTAssertEqual(Array(frames[3].prefix(2)), [0x01, 0x68])
        for f in frames {
            XCTAssertLessThanOrEqual(f.count, 182, "no frame may need a long write (a write with ATT offset != 0 is refused)")
        }
    }

    func testKeyImportPlanIsAcceptedByThePeer() throws {
        for budget in [182, 244, 514] {
            let frames = try XCTUnwrap(
                EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: popInputs, maxWriteLength: budget))
            var peer = KeyImportPeer()
            for f in frames { try peer.write(f) }
            XCTAssertEqual(peer.imported, [UInt8](pkg), "budget \(budget)")
            XCTAssertEqual(peer.importedWithPop, true, "budget \(budget)")
        }
    }

    func testKeyImportPlanWithoutPopInputsHasNoSentinelFrame() throws {
        let frames = try XCTUnwrap(
            EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: nil, maxWriteLength: 22))
        XCTAssertEqual(frames, EarbudKeyImportFragmenter.fragment(pkg, mtuPayload: 20))
        var peer = KeyImportPeer()
        for f in frames { try peer.write(f) }
        XCTAssertEqual(peer.importedWithPop, false)
    }

    func testKeyImportPlanRefusesABudgetThatCannotCarryThePopInputsFrame() {
        XCTAssertNil(EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: popInputs, maxWriteLength: 20))
        XCTAssertNil(EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: popInputs, maxWriteLength: 81))
        let frames = EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: popInputs, maxWriteLength: 82)
        XCTAssertNotNil(frames)
        XCTAssertEqual(frames?.count, 1 + 21, "fragments of 80 B: 1668 / 80 = 21 frames")
    }

    func testKeyImportPlanRefusesABudgetBelowTheMinimumFrame() {
        XCTAssertNil(EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: nil, maxWriteLength: 2))
        XCTAssertNil(EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: nil, maxWriteLength: 0))
        XCTAssertNotNil(EarbudKeyImportFragmenter.writeFrames(pkg: pkg, popInputs: nil, maxWriteLength: 3))
    }

    /// A client that frames c3 with LITTLE-endian offsets, replayed on the model, so the model proves it catches the error.
    func testTheShippedLittleEndianFramingWasRefusedFromTheSecondFragment() {
        var legacy: [Data] = []
        var offset = 0
        while offset < pkg.count {
            let len = min(180, pkg.count - offset)
            var f = Data([UInt8(offset & 0xFF), UInt8((offset >> 8) & 0xFF)])   // LITTLE-endian: wrong for c3
            f.append(pkg[offset..<(offset + len)])
            legacy.append(f)
            offset += len
        }
        var peer = KeyImportPeer()
        XCTAssertNoThrow(try peer.write(legacy[0]), "the first fragment (offset 0) is the same in both byte orders")
        XCTAssertThrowsError(try peer.write(legacy[1]))
    }

    func testThePopInputsFrameWrittenAfterThePackageIsNotUsed() throws {
        var peer = KeyImportPeer()
        for f in EarbudKeyImportFragmenter.fragment(pkg, mtuPayload: 180) { try peer.write(f) }
        try peer.write(popInputs)
        XCTAssertEqual(peer.imported, [UInt8](pkg))
        XCTAssertEqual(peer.importedWithPop, false)
    }

    // MARK: - PAIR_BEGIN (c5)

    func testPairBeginFramesAreLittleEndianContiguousAndFitTheWrite() throws {
        let payload = Data((0..<1632).map { UInt8(($0 * 13 + 5) & 0xFF) })
        let frames = try XCTUnwrap(EarbudPairGatt.pairBeginFrames(payload, maxWriteLength: 182))

        XCTAssertEqual(frames.count, 10, "1632 B in 180 B of data per frame")
        // Second frame starts at byte 180 = 0x00B4: little-endian B4 00 (c3 is the other way round).
        XCTAssertEqual(Array(frames[1].prefix(2)), [0xB4, 0x00])
        // Byte 1440 = 0x05A0 starts the ninth frame.
        XCTAssertEqual(Array(frames[8].prefix(2)), [0xA0, 0x05])
        for f in frames { XCTAssertLessThanOrEqual(f.count, 182) }

        var peer = PairBeginPeer()
        for f in frames { try peer.write(f) }
        XCTAssertEqual(peer.accepted, [UInt8](payload))
    }

    func testPairBeginFramesAtTheDefaultMtu() throws {
        let payload = Data(repeating: 0x5C, count: 1632)
        let frames = try XCTUnwrap(EarbudPairGatt.pairBeginFrames(payload, maxWriteLength: 20))
        XCTAssertEqual(frames.count, 91, "18 B of data per frame: 1632 / 18 = 90.67")
        var peer = PairBeginPeer()
        for f in frames { try peer.write(f) }
        XCTAssertEqual(peer.accepted, [UInt8](payload))
    }

    func testPairBeginFramesRefuseTooSmallABudgetOrAnEmptyPayload() {
        XCTAssertNil(EarbudPairGatt.pairBeginFrames(Data(repeating: 1, count: 1632), maxWriteLength: 2))
        XCTAssertNil(EarbudPairGatt.pairBeginFrames(Data(), maxWriteLength: 182))
    }

    func testBigEndianFramesWouldCorruptPairBegin() throws {
        let payload = Data(repeating: 0x21, count: 1632)
        let wrongOrder = EarbudKeyImportFragmenter.fragment(payload, mtuPayload: 180)
        var peer = PairBeginPeer()
        var refused = false
        for f in wrongOrder {
            do { try peer.write(f) } catch { refused = true; break }
        }
        XCTAssertTrue(refused, "offset 180 read little-endian is 46080: out of range")
    }
}
