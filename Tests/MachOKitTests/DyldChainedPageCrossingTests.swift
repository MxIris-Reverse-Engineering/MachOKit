import XCTest
@testable import MachOKit

/// Formats with a stride of four bytes let an eight-byte slot start in the last
/// four bytes of a page. The kernels macOS installs have one such slot each, and
/// dyld follows the chain to it.
final class DyldChainedPageCrossingTests: XCTestCase {
    private let segmentOffset = 0x1000
    private let payloadOffset = 0x3000

    func testSlotRunningIntoTheFollowingPageIsFound() throws {
        let machO = try MachOFile(data: fixture())
        let fixups = try XCTUnwrap(machO.dyldChainedFixups)
        let segment = try XCTUnwrap(fixups.startsInSegments(of: fixups.startsInImage).first)

        let pointers = fixups.pointers(of: segment, in: machO)
        XCTAssertEqual(pointers.map(\.offset), [0x1010, 0x1FFC, 0x2020])
        XCTAssertEqual(pointers.compactMap { $0.fixupInfo.rebase?.target }, [0x1100, 0x1200, 0x1300])

        XCTAssertEqual(fixups.pointer(for: 0x1FFC, in: machO)?.fixupInfo.rebase?.target, 0x1200)
        XCTAssertEqual(fixups.pointer(forFileOffset: 0x1FFC, in: machO)?.offset, 0x1FFC)
        XCTAssertEqual(machO.resolveRebase(at: 0x1FFC), 0x1200)
        XCTAssertEqual(
            fixups.pointers(inFileRange: 0x1FF8 ..< 0x2000, in: machO).map(\.offset),
            [0x1FFC]
        )
    }

    /// The last page has no page behind it to run into.
    func testSlotRunningPastTheSegmentIsRejected() throws {
        let machO = try MachOFile(data: fixture(continuesPastTheSegment: true))
        let fixups = try XCTUnwrap(machO.dyldChainedFixups)
        let segment = try XCTUnwrap(fixups.startsInSegments(of: fixups.startsInImage).first)

        XCTAssertEqual(fixups.pointers(of: segment, in: machO).map(\.offset), [0x1010, 0x1FFC, 0x2020])
        XCTAssertNil(fixups.pointer(for: 0x2FFC, in: machO))
        XCTAssertNil(machO.resolveRebase(at: 0x2FFC))
    }

    /// Two pages of one segment, whose VM offsets are its file offsets.
    private func fixture(continuesPastTheSegment: Bool = false) -> Data {
        let payloadSize = 64
        var data = Data(count: payloadOffset + payloadSize)

        func store<T>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value) {
                data.replaceSubrange(offset ..< offset + $0.count, with: $0)
            }
        }

        let segmentCommandSize = MemoryLayout<segment_command_64>.size
        let fixupsCommandSize = MemoryLayout<linkedit_data_command>.size
        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.filetype = UInt32(MH_DYLIB)
        let segments = [
            (name: "__DATA", offset: segmentOffset, size: 0x2000),
            (name: "__TEXT", offset: 0, size: 0x1000),
            (name: "__LINKEDIT", offset: payloadOffset, size: payloadSize)
        ]
        header.ncmds = UInt32(segments.count + 1)
        header.sizeofcmds = UInt32(segments.count * segmentCommandSize + fixupsCommandSize)
        store(header, at: 0)

        for (index, segment) in segments.enumerated() {
            var command = segment_command_64()
            command.cmd = UInt32(LC_SEGMENT_64)
            command.cmdsize = UInt32(segmentCommandSize)
            command.vmaddr = UInt64(segment.offset)
            command.vmsize = UInt64(segment.size)
            command.fileoff = UInt64(segment.offset)
            command.filesize = UInt64(segment.size)
            withUnsafeMutableBytes(of: &command.segname) { $0.copyBytes(from: segment.name.utf8) }
            store(command, at: MemoryLayout<mach_header_64>.size + index * segmentCommandSize)
        }

        var command = linkedit_data_command()
        command.cmd = UInt32(LC_DYLD_CHAINED_FIXUPS)
        command.cmdsize = UInt32(fixupsCommandSize)
        command.dataoff = UInt32(payloadOffset)
        command.datasize = UInt32(payloadSize)
        store(command, at: MemoryLayout<mach_header_64>.size + segments.count * segmentCommandSize)

        var fixups = DyldChainedFixupsHeader.Layout()
        fixups.starts_offset = 28
        store(fixups, at: payloadOffset)
        store(UInt32(1), at: payloadOffset + 28) // seg_count
        store(UInt32(8), at: payloadOffset + 32) // seg_info_offset[0]

        var starts = DyldChainedStartsInSegment.Layout()
        starts.size = 26
        starts.page_size = 0x1000
        starts.pointer_format = UInt16(DYLD_CHAINED_PTR_64_OFFSET)
        starts.segment_offset = UInt64(segmentOffset)
        starts.page_count = 2
        starts.page_start = 0x10
        store(starts, at: payloadOffset + 36)
        store(UInt16(0x20), at: payloadOffset + 60) // page_start[1]

        // `next` counts strides of four bytes.
        func next(_ distance: Int) -> UInt64 { UInt64(distance / 4) << 51 }
        store(next(0xFFC - 0x10) | 0x1100, at: segmentOffset + 0x10)
        store(UInt64(0x1200), at: segmentOffset + 0xFFC)
        store((continuesPastTheSegment ? next(0xFFC - 0x20) : 0) | 0x1300, at: segmentOffset + 0x1020)
        return data
    }
}
