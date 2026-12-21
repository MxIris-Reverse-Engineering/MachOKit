import XCTest
@_spi(Support) @testable import MachOKit

/// A kernel's segments sit above 2^63: the x86_64 kernel's `__TEXT` starts
/// at 0xffffff8000200000. `virtualMemoryAddress` and `Section.address` widen
/// the load command's `UInt64` to `Int` with `numericCast`, which traps there,
/// so MachOKit's own reads must not go through them. Opening
/// `/System/Library/Kernels/kernel` and reading its symbol table crashed in
/// `_fileSliceForLinkEditData`.
///
/// The file below has the shape of such an image: `__TEXT` from offset 0 at
/// 0xffffff8000200000 with one `__text` section, `__LINKEDIT` after it, and
/// an `LC_SYMTAB` naming one symbol.
final class SegmentAddressAboveIntMaxTests: XCTestCase {
    private static let textAddress: UInt64 = 0xFFFF_FF80_0020_0000
    private static let textSectionAddress: UInt64 = 0xFFFF_FF80_0020_1000
    private static let textSectionFileOffset: UInt32 = 0x1000
    private static let linkEditAddress: UInt64 = 0xFFFF_FF80_0020_4000
    private static let linkEditFileOffset: UInt64 = 0x4000
    private static let linkEditFileSize: UInt64 = 0x40
    private static let symbolName = "_start"

    private static func makeImage() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditFileSize))
        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }
        func writeName(_ name: String, at offset: Int) {
            for (index, byte) in name.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }
        func writeSegment(
            named name: String,
            at offset: Int,
            address: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32,
            numberOfSections: UInt32
        ) {
            write(UInt32(0x19), at: offset) // LC_SEGMENT_64
            write(UInt32(72 + 80 * Int(numberOfSections)), at: offset + 4) // cmdsize
            writeName(name, at: offset + 8) // segname
            write(address, at: offset + 24) // vmaddr
            write(UInt64(0x4000), at: offset + 32) // vmsize
            write(fileOffset, at: offset + 40) // fileoff
            write(fileSize, at: offset + 48) // filesize
            write(protection, at: offset + 56) // maxprot
            write(protection, at: offset + 60) // initprot
            write(numberOfSections, at: offset + 64) // nsects
        }

        // mach_header_64
        write(UInt32(0xFEED_FACF), at: 0) // MH_MAGIC_64
        write(UInt32(0x0100_0007), at: 4) // CPU_TYPE_X86_64
        write(UInt32(3), at: 8) // CPU_SUBTYPE_X86_64_ALL
        write(UInt32(2), at: 12) // MH_EXECUTE
        write(UInt32(3), at: 16) // ncmds
        write(UInt32(152 + 72 + 24), at: 20) // sizeofcmds

        writeSegment(
            named: "__TEXT",
            at: 32,
            address: textAddress,
            fileOffset: 0,
            fileSize: linkEditFileOffset,
            protection: 5,
            numberOfSections: 1
        )
        // section_64 __TEXT,__text
        writeName("__text", at: 104) // sectname
        writeName("__TEXT", at: 120) // segname
        write(textSectionAddress, at: 136) // addr
        write(UInt64(0x10), at: 144) // size
        write(textSectionFileOffset, at: 152) // offset
        write(UInt32(0x8000_0400), at: 168) // S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS

        writeSegment(
            named: "__LINKEDIT",
            at: 184,
            address: linkEditAddress,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditFileSize,
            protection: 1,
            numberOfSections: 0
        )

        // symtab_command
        write(UInt32(0x2), at: 256) // LC_SYMTAB
        write(UInt32(24), at: 260) // cmdsize
        write(UInt32(linkEditFileOffset), at: 264) // symoff
        write(UInt32(1), at: 268) // nsyms
        write(UInt32(linkEditFileOffset + 0x10), at: 272) // stroff
        write(UInt32(0x10), at: 276) // strsize

        // nlist_64 for _start, in __text
        let symbolOffset = Int(linkEditFileOffset)
        write(UInt32(1), at: symbolOffset) // n_strx
        write(UInt8(0x0F), at: symbolOffset + 4) // N_SECT | N_EXT
        write(UInt8(1), at: symbolOffset + 5) // n_sect
        write(textSectionAddress, at: symbolOffset + 8) // n_value
        writeName(symbolName, at: symbolOffset + 0x10 + 1) // string table: "\0_start\0"

        return bytes
    }

    private func makeFile() throws -> MachOFile {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SegmentAddressAboveIntMax-\(UUID().uuidString)")
        try Data(Self.makeImage()).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try MachOFile(url: url)
    }

    func testTheSymbolTableOfAnImageAboveIntMaxCanBeRead() throws {
        let machO = try makeFile()
        XCTAssertEqual(machO.symbols.map(\.name), [Self.symbolName])
    }

    /// `fileOffset(of:)` preserves high-half kernel addresses instead of
    /// stripping their top bits with a userland mask, and maps the section's
    /// virtual address back to its exact file offset.
    func testMappingAnAddressWalksSegmentsAboveIntMax() throws {
        let machO = try makeFile()
        XCTAssertEqual(machO.fileOffset(of: Self.textSectionAddress), UInt64(Self.textSectionFileOffset))
        XCTAssertEqual(machO.stripPointerTags(of: Self.textSectionAddress), Self.textSectionAddress)
        XCTAssertTrue(machO.contains(unslidAddress: Self.textSectionAddress))
    }

    func testHighHalfSectionDataAndSegmentRangesDoNotTrap() throws {
        let machO = try makeFile()
        let text = try XCTUnwrap(machO.segments64.first { $0.segmentName == "__TEXT" })
        XCTAssertEqual(text.virtualMemoryRange, Self.textAddress ..< (Self.textAddress + 0x4000))
        XCTAssertEqual(text.fileBackedVirtualMemoryRange, Self.textAddress ..< (Self.textAddress + Self.linkEditFileOffset))

        let textSection = try XCTUnwrap(machO.sections64.first { $0.sectionName == "__text" })
        XCTAssertEqual(textSection.unsignedAddress, Self.textSectionAddress)
        XCTAssertEqual(textSection.unsignedSize, 0x10)
        XCTAssertEqual(textSection.data(in: machO)?.count, 0x10)
    }

    func testTheSegmentAddressReadsInFullFromTheLayout() throws {
        let machO = try makeFile()
        let text = try XCTUnwrap(machO.segments64.first { $0.segmentName == "__TEXT" })
        XCTAssertEqual(text.layout.vmaddr, Self.textAddress)
        XCTAssertEqual(machO.preferredLoadAddress, Self.textAddress)
    }
}
