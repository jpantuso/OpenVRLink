// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import VRLinkCore

final class AssemblerTests: XCTestCase {
    /// Builds a synthetic HEVC keyframe with parameter sets, an IDR slice header, and filler bytes that cannot form a start code.
    private func frame(bytes count: Int, seed: UInt8) -> Bytes {
        var out: Bytes = [0, 0, 0, 1, 0x40, 0x01, 0x0C, 0, 0, 0, 1, 0x42, 0x01, 0x01, 0, 0, 0, 1, 0x44, 0x01, 0xC0, 0, 0, 0, 1, 0x26, 0x01]
        var value = seed
        while out.count < count {
            value = value &* 73 &+ 41
            out.append(value | 0x02)
        }
        return out
    }

    /// Splits a frame into 1024-byte data packets and generates P and Q parity packets for each 8-packet stripe.
    private func packets(_ data: Bytes, id: UInt16) -> (data: [SVLElement], parity: [SVLElement]) {
        let count = (data.count + 1023) / 1024
        var dataPackets: [SVLElement] = [], parity: [SVLElement] = []
        for index in 0..<count {
            dataPackets.append(SVLElement(.videoPacket, id: id, index: UInt16(index), value: Bytes(data[index * 1024..<min(data.count, index * 1024 + 1024)])))
        }
        for stripe in 0..<(count + 7) / 8 {
            let blocks: [Bytes] = (0..<8).map { slot in
                let index = stripe * 8 + slot
                guard index < count else { return Bytes(repeating: 0, count: 1024) }
                var block = Bytes(dataPackets[index].value)
                block.append(zeros: 1024 - block.count)
                return block
            }
            let (p, q) = FEC.encode(blocks)
            parity.append(SVLElement(.videoPacket, id: id, index: UInt16(0x800 + stripe * 2), value: p))
            parity.append(SVLElement(.videoPacket, id: id, index: UInt16(0x800 + stripe * 2 + 1), value: q))
        }
        return (dataPackets, parity)
    }

    private func descriptor(id: UInt16, size: Int) -> FrameDescriptor {
        var value = Bytes(repeating: 0, count: 0x20 + 0xF0)
        for index in 0..<4 { value[0x08 + index] = UInt8(truncatingIfNeeded: size >> (index * 8)) }
        return FrameDescriptor(SVLElement(.frameDescriptor, id: id, value: value))
    }

    func testFrameComesOutByteForByteWithTwoPacketsLostPerStripe() {
        let original = frame(bytes: 20 * 1024 + 300, seed: 5)
        let sent = packets(original, id: 0)
        let assembler = FrameAssembler(now: 0)
        assembler.accept(descriptor: descriptor(id: 0, size: original.count), group: 0, now: 0)
        // Drop packets 1 and 6 from the first stripe, packet 9 from the second, and the short final packet.
        for packet in sent.data where ![1, 6, 9, 20].contains(Int(packet.index)) { assembler.accept(packet: packet, now: 1) }
        XCTAssertTrue(assembler.takeFrames().isEmpty)
        for packet in sent.parity { assembler.accept(packet: packet, now: 2) }
        let frames = assembler.takeFrames()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(Bytes(frames[0].data.bytes), original)
        XCTAssertEqual(assembler.repairedByFEC, 4)
    }

    func testLostPacketsAreAskedForAndThenComplete() {
        let original = frame(bytes: 20 * 1024 + 300, seed: 7)
        let sent = packets(original, id: 0)
        let assembler = FrameAssembler(now: 0)
        assembler.accept(descriptor: descriptor(id: 0, size: original.count), group: 0, now: 0)
        // Drop three packets from the first stripe, which exceeds what FEC parity can repair alone.
        for packet in sent.data where ![1, 4, 6].contains(Int(packet.index)) { assembler.accept(packet: packet, now: 1) }
        for packet in sent.parity { assembler.accept(packet: packet, now: 2) }
        XCTAssertTrue(assembler.takeFrames().isEmpty)
        assembler.tick(now: 10_000)
        let requests = assembler.takeRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.value, [1, 0, 4, 0, 6, 0])
        // Once one retransmitted packet arrives, FEC can repair the remaining two.
        assembler.accept(packet: sent.data[4], now: 11_000)
        let frames = assembler.takeFrames()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first.map { Bytes($0.data.bytes) }, original)
    }

    func testPacketsBeforeTheDescriptorAreKept() {
        let original = frame(bytes: 3 * 1024, seed: 9)
        let sent = packets(original, id: 0)
        let assembler = FrameAssembler(now: 0)
        for packet in sent.data { assembler.accept(packet: packet, now: 1) }      // frame size is unknown yet, though all packets here are full-length
        assembler.accept(descriptor: descriptor(id: 0, size: original.count), group: 0, now: 2)
        let frames = assembler.takeFrames()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(Bytes(frames[0].data.bytes), original)
    }

    func testTakenMemoryLeavesTheBufferEmpty() {
        let buffer = FrameBuffer(copying: [1, 2, 3])
        let taken = buffer.takeMemory()
        XCTAssertEqual(taken?.count, 3)
        XCTAssertNil(buffer.takeMemory())
        XCTAssertEqual(buffer.bytes.count, 0)
        free(taken?.baseAddress)
    }

    func testMalformedPacketsAndDescriptorsDoNotCrash() {
        let assembler = FrameAssembler(now: 0)
        // Oversized descriptor is ignored.
        assembler.accept(descriptor: descriptor(id: 0, size: FrameAssembler.maxFrameSize + 1024), group: 0, now: 0)
        // Short packet allocates a small buffer; a conflicting larger descriptor must not overwrite its size.
        assembler.accept(packet: SVLElement(.videoPacket, id: 1, index: 0, value: Bytes(repeating: 1, count: 100)), now: 1)
        assembler.accept(descriptor: descriptor(id: 1, size: 8192), group: 0, now: 2)
        assembler.accept(packet: SVLElement(.videoPacket, id: 1, index: 5, value: Bytes(repeating: 2, count: 1024)), now: 3)
        // Truncated parity packet is ignored instead of trapping in FEC.
        assembler.accept(packet: SVLElement(.videoPacket, id: 1, index: UInt16(FrameAssembler.firstParityID), value: Bytes(repeating: 3, count: 16)), now: 4)
        XCTAssertTrue(assembler.takeFrames().isEmpty)

        // ValueTransport rejects mismatched total length for an in-progress transfer.
        let vt = ValueTransport()
        var chunk0: Bytes = [0x81, 0x05, 0x00, 0x00]
        chunk0.append(integer: UInt32(1000))
        chunk0.append(contentsOf: Bytes(repeating: 0xAA, count: 128))
        XCTAssertTrue(vt.receive(chunk0).isEmpty)
        var badChunk7: Bytes = [0x81, 0x05, 0x07, 0x00]
        badChunk7.append(integer: UInt32(2000))
        badChunk7.append(contentsOf: Bytes(repeating: 0xBB, count: 128))
        XCTAssertTrue(vt.receive(badChunk7).isEmpty)

        // ProtoMessage rejects huge varint length without trapping.
        let hugeProto: Bytes = [0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
        XCTAssertNil(ProtoMessage(hugeProto))

        // WireReader.list stops immediately when a declared count overruns the buffer.
        var reader = WireReader([0xFF, 0xFF, 0xFF, 0x7F])
        let items: [UInt8] = reader.list { $0.integer(UInt8.self) }
        XCTAssertTrue(reader.overran)
        XCTAssertLessThanOrEqual(items.count, 1)
    }
}
