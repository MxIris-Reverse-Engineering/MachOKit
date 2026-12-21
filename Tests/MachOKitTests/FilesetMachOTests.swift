import XCTest
@testable import MachOKit

/// Synthetic `MH_FILESET` kernelcache covering:
/// - outer high-half segments (`__TEXT`, `__DATA_CONST`, `__LINKEDIT`)
/// - two embedded images (`com.apple.kernel` and `com.apple.driver.SyntheticDriver`)
///   whose headers sit at non-zero offsets while their segment `fileoff` and
///   `LC_SYMTAB` offsets remain relative to file offset 0
/// - outer `LC_DYLD_CHAINED_FIXUPS` using `DYLD_CHAINED_PTR_64_KERNEL_CACHE` across
///   two 16 KiB pages, verifying paged range walks and child rebase delegation
final class FilesetMachOTests: XCTestCase {
    private static let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
    private static let kernelEntryAddress: UInt64 = 0xFFFF_FE00_0700_8000
    private static let kernelEntryFileOffset: UInt64 = 0x4000
    private static let driverEntryAddress: UInt64 = 0xFFFF_FE00_0700_C000
    private static let driverEntryFileOffset: UInt64 = 0x8000

    private static let dataConstAddress: UInt64 = 0xFFFF_FE00_0701_0000
    private static let dataConstFileOffset: UInt64 = 0xC000
    private static let dataConstSize: UInt64 = 0x8000 // two 16 KiB pages: 0xC000..0x10000 and 0x10000..0x14000

    private static let linkEditAddress: UInt64 = 0xFFFF_FE00_0701_8000
    private static let linkEditFileOffset: UInt64 = 0x14000
    private static let linkEditFileSize: UInt64 = 0x1000

    // Chained fixup pointer locations inside __DATA_CONST
    // Page 0 (0xC000): kernel pointer at 0xC010 -> target runtime offset 0x4200, second at 0xC020 -> 0x4300
    // Page 1 (0x10000): driver pointer at 0x10018 -> target runtime offset 0x8400 (auth, cacheLevel 1, diversity 0x1234)
    private static let page0FirstSlot: UInt64 = 0xC010
    private static let page0SecondSlot: UInt64 = 0xC020
    private static let page1FirstSlot: UInt64 = 0x10018

    private static let page0FirstTargetOffset: UInt64 = 0x4200
    private static let page0SecondTargetOffset: UInt64 = 0x4300
    private static let page1FirstTargetOffset: UInt64 = 0x8400

    private static let kernelBundleIdentifier = "com.apple.kernel"
    private static let driverBundleIdentifier = "com.apple.driver.SyntheticDriver"

    private static func makeKernelCacheRebaseWord(
        target: UInt64,
        cacheLevel: UInt64 = 0,
        diversity: UInt64 = 0,
        addrDiv: UInt64 = 0,
        key: UInt64 = 0,
        next: UInt64 = 0,
        isAuth: UInt64 = 0
    ) -> UInt64 {
        (target & 0x3FFF_FFFF)
            | ((cacheLevel & 0x3) << 30)
            | ((diversity & 0xFFFF) << 32)
            | ((addrDiv & 0x1) << 48)
            | ((key & 0x3) << 49)
            | ((next & 0xFFF) << 51)
            | ((isAuth & 0x1) << 63)
    }

    private static func makeSyntheticFileset() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditFileSize))

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }

        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }

        func writeSegment64(
            named name: String,
            at offset: Int,
            vmaddr: UInt64,
            vmsize: UInt64,
            fileoff: UInt64,
            filesize: UInt64,
            prot: Int32
        ) {
            write(UInt32(0x19), at: offset) // LC_SEGMENT_64
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(vmaddr, at: offset + 24)
            write(vmsize, at: offset + 32)
            write(fileoff, at: offset + 40)
            write(filesize, at: offset + 48)
            write(prot, at: offset + 56)
            write(prot, at: offset + 60)
            write(UInt32(0), at: offset + 64)
        }

        func writeFilesetEntry(
            id: String,
            at offset: Int,
            vmaddr: UInt64,
            fileoff: UInt64
        ) -> Int {
            let stringBytes = id.utf8.count + 1
            let rawSize = 32 + stringBytes
            let cmdsize = (rawSize + 7) & ~7
            write(UInt32(0x8000_0035), at: offset) // LC_FILESET_ENTRY
            write(UInt32(cmdsize), at: offset + 4)
            write(vmaddr, at: offset + 8)
            write(fileoff, at: offset + 16)
            write(UInt32(32), at: offset + 24) // entry_id.offset
            write(UInt32(0), at: offset + 28) // reserved
            writeString(id, at: offset + 32)
            return cmdsize
        }

        // Linkedit layout (at 0x14000):
        //   0x14000: kernel nlist_64 (16 bytes)
        //   0x14010: driver nlist_64 (16 bytes)
        //   0x14040: shared string table
        //   0x14100: LC_DYLD_CHAINED_FIXUPS payload
        let kernelSymOff = Int(linkEditFileOffset)
        let driverSymOff = Int(linkEditFileOffset) + 16
        let strTabOff = Int(linkEditFileOffset) + 0x40
        let fixupsOff = Int(linkEditFileOffset) + 0x100

        // Shared string table: "\0__ZN8OSObject10gMetaClassE\0__ZN15SyntheticDriver10gMetaClassE\0"
        let kernelSymName = "__ZN8OSObject10gMetaClassE"
        let driverSymName = "__ZN15SyntheticDriver10gMetaClassE"
        let kernelStrX = 1
        let driverStrX = kernelStrX + kernelSymName.utf8.count + 1
        writeString(kernelSymName, at: strTabOff + kernelStrX)
        writeString(driverSymName, at: strTabOff + driverStrX)
        let strTabSize = driverStrX + driverSymName.utf8.count + 1

        // kernel nlist_64
        write(UInt32(kernelStrX), at: kernelSymOff)
        write(UInt8(0x0F), at: kernelSymOff + 4) // N_SECT | N_EXT
        write(UInt8(1), at: kernelSymOff + 5)
        write(dataConstAddress + 0x10, at: kernelSymOff + 8)

        // driver nlist_64
        write(UInt32(driverStrX), at: driverSymOff)
        write(UInt8(0x0F), at: driverSymOff + 4)
        write(UInt8(1), at: driverSymOff + 5)
        write(dataConstAddress + 0x4018, at: driverSymOff + 8)

        // Chained fixups payload at fixupsOff:
        // dyld_chained_fixups_header (28 bytes)
        write(UInt32(0), at: fixupsOff + 0) // fixups_version
        write(UInt32(32), at: fixupsOff + 4) // starts_offset
        write(UInt32(128), at: fixupsOff + 8) // imports_offset
        write(UInt32(128), at: fixupsOff + 12) // symbols_offset
        write(UInt32(0), at: fixupsOff + 16) // imports_count
        write(UInt32(1), at: fixupsOff + 20) // imports_format
        write(UInt32(0), at: fixupsOff + 24) // symbols_format

        // dyld_chained_starts_in_image at fixupsOff + 32 (3 segments: __TEXT, __DATA_CONST, __LINKEDIT)
        let startsInImageOff = fixupsOff + 32
        write(UInt32(3), at: startsInImageOff + 0) // seg_count = 3
        write(UInt32(0), at: startsInImageOff + 4) // seg[0] (__TEXT): no fixups
        write(UInt32(20), at: startsInImageOff + 8) // seg[1] (__DATA_CONST): offset 20 from startsInImage
        write(UInt32(0), at: startsInImageOff + 12) // seg[2] (__LINKEDIT): no fixups

        // dyld_chained_starts_in_segment at startsInImageOff + 20
        let segStartsOff = startsInImageOff + 20
        write(UInt32(26), at: segStartsOff + 0) // size
        write(UInt16(0x4000), at: segStartsOff + 4) // page_size = 16 KiB
        write(UInt16(8), at: segStartsOff + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segStartsOff + 8) // segment_offset = 0xC000
        write(UInt32(0), at: segStartsOff + 16) // max_valid_pointer
        write(UInt16(2), at: segStartsOff + 20) // page_count = 2
        write(UInt16(0x10), at: segStartsOff + 22) // page_start[0] = 0x10 -> 0xC010
        write(UInt16(0x18), at: segStartsOff + 24) // page_start[1] = 0x18 -> 0x10018

        // Write actual chained pointer words in __DATA_CONST
        // stride = 4 bytes: next = 4 -> 0x10 + 16 = 0x20
        write(
            makeKernelCacheRebaseWord(target: page0FirstTargetOffset, next: 4),
            at: Int(page0FirstSlot)
        )
        write(
            makeKernelCacheRebaseWord(target: page0SecondTargetOffset, next: 0),
            at: Int(page0SecondSlot)
        )
        write(
            makeKernelCacheRebaseWord(
                target: page1FirstTargetOffset,
                cacheLevel: 1,
                diversity: 0x1234,
                addrDiv: 1,
                key: 2,
                next: 0,
                isAuth: 1
            ),
            at: Int(page1FirstSlot)
        )

        // Outer MH_FILESET load commands starting at offset 32
        var cursor = 32
        writeSegment64(
            named: "__TEXT",
            at: cursor,
            vmaddr: outerTextAddress,
            vmsize: 0xC000,
            fileoff: 0,
            filesize: 0xC000,
            prot: 5
        )
        cursor += 72
        writeSegment64(
            named: "__DATA_CONST",
            at: cursor,
            vmaddr: dataConstAddress,
            vmsize: dataConstSize,
            fileoff: dataConstFileOffset,
            filesize: dataConstSize,
            prot: 3
        )
        cursor += 72
        writeSegment64(
            named: "__LINKEDIT",
            at: cursor,
            vmaddr: linkEditAddress,
            vmsize: linkEditFileSize,
            fileoff: linkEditFileOffset,
            filesize: linkEditFileSize,
            prot: 1
        )
        cursor += 72
        // LC_DYLD_CHAINED_FIXUPS
        write(UInt32(0x8000_0034), at: cursor)
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOff), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16
        cursor += writeFilesetEntry(
            id: kernelBundleIdentifier,
            at: cursor,
            vmaddr: kernelEntryAddress,
            fileoff: kernelEntryFileOffset
        )
        cursor += writeFilesetEntry(
            id: driverBundleIdentifier,
            at: cursor,
            vmaddr: driverEntryAddress,
            fileoff: driverEntryFileOffset
        )

        // Outer mach_header_64
        write(UInt32(0xFEED_FACF), at: 0) // MH_MAGIC_64
        write(UInt32(0x0100_000C), at: 4) // CPU_TYPE_ARM64
        write(UInt32(0xC000_0002), at: 8) // CPU_SUBTYPE_ARM64E + kernel caps
        write(UInt32(0xC), at: 12) // MH_FILESET
        write(UInt32(6), at: 16) // ncmds
        write(UInt32(cursor - 32), at: 20) // sizeofcmds

        // Helper to emit a child Mach-O at `entryOffset` with segments and symtab relative to file offset 0
        func writeChildMachO(
            at entryOffset: Int,
            fileType: UInt32,
            textVM: UInt64,
            textFileOff: UInt64,
            dataVM: UInt64,
            dataFileOff: UInt64,
            symOff: Int
        ) {
            var childCursor = entryOffset + 32
            writeSegment64(
                named: "__TEXT",
                at: childCursor,
                vmaddr: textVM,
                vmsize: 0x4000,
                fileoff: textFileOff,
                filesize: 0x4000,
                prot: 5
            )
            childCursor += 72
            writeSegment64(
                named: "__DATA_CONST",
                at: childCursor,
                vmaddr: dataVM,
                vmsize: 0x4000,
                fileoff: dataFileOff,
                filesize: 0x4000,
                prot: 3
            )
            childCursor += 72
            writeSegment64(
                named: "__LINKEDIT",
                at: childCursor,
                vmaddr: linkEditAddress,
                vmsize: linkEditFileSize,
                fileoff: linkEditFileOffset,
                filesize: linkEditFileSize,
                prot: 1
            )
            childCursor += 72
            // LC_SYMTAB (file offsets relative to outer fileset 0)
            write(UInt32(0x2), at: childCursor)
            write(UInt32(24), at: childCursor + 4)
            write(UInt32(symOff), at: childCursor + 8)
            write(UInt32(1), at: childCursor + 12)
            write(UInt32(strTabOff), at: childCursor + 16)
            write(UInt32(strTabSize), at: childCursor + 20)
            childCursor += 24

            write(UInt32(0xFEED_FACF), at: entryOffset + 0)
            write(UInt32(0x0100_000C), at: entryOffset + 4)
            write(UInt32(0xC000_0002), at: entryOffset + 8)
            write(fileType, at: entryOffset + 12)
            write(UInt32(4), at: entryOffset + 16)
            write(UInt32(childCursor - (entryOffset + 32)), at: entryOffset + 20)
        }

        writeChildMachO(
            at: Int(kernelEntryFileOffset),
            fileType: 0x2, // MH_EXECUTE
            textVM: kernelEntryAddress,
            textFileOff: kernelEntryFileOffset,
            dataVM: dataConstAddress,
            dataFileOff: dataConstFileOffset,
            symOff: kernelSymOff
        )
        writeChildMachO(
            at: Int(driverEntryFileOffset),
            fileType: 0xB, // MH_KEXT_BUNDLE
            textVM: driverEntryAddress,
            textFileOff: driverEntryFileOffset,
            dataVM: dataConstAddress + 0x4000,
            dataFileOff: dataConstFileOffset + 0x4000,
            symOff: driverSymOff
        )

        return bytes
    }

    private func makeFilesetFile() throws -> MachOFile {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilesetMachOTests-\(UUID().uuidString)")
        try Data(Self.makeSyntheticFileset()).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try MachOFile(url: url)
    }

    func testFilesetEntriesAndChildMachOFilesReadWithoutDoubleOffset() throws {
        let fileset = try makeFilesetFile()
        XCTAssertEqual(fileset.header.fileType, .fileset)
        XCTAssertFalse(fileset.isLoadedFromFileset)
        XCTAssertNil(fileset.fileset)

        let entries = fileset.filesetEntries
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].entryId(in: fileset), Self.kernelBundleIdentifier)
        XCTAssertEqual(entries[0].unsignedVirtualMemoryAddress, Self.kernelEntryAddress)
        XCTAssertEqual(entries[0].unsignedFileOffset, Self.kernelEntryFileOffset)
        XCTAssertEqual(entries[1].entryId(in: fileset), Self.driverBundleIdentifier)
        XCTAssertEqual(entries[1].unsignedVirtualMemoryAddress, Self.driverEntryAddress)
        XCTAssertEqual(entries[1].unsignedFileOffset, Self.driverEntryFileOffset)

        let children = try fileset.filesetMachOFiles()
        XCTAssertEqual(children.count, 2)

        let kernel = children[0]
        XCTAssertTrue(kernel.isLoadedFromFileset)
        XCTAssertEqual(kernel.headerStartOffset, 0)
        XCTAssertEqual(kernel.headerStartOffsetInFileset, Int(Self.kernelEntryFileOffset))
        XCTAssertEqual(kernel.imagePath, Self.kernelBundleIdentifier)
        XCTAssertIdentical(kernel.fileset, fileset)
        XCTAssertEqual(kernel.symbols.map(\.name), ["__ZN8OSObject10gMetaClassE"])

        let driver = children[1]
        XCTAssertTrue(driver.isLoadedFromFileset)
        XCTAssertEqual(driver.headerStartOffset, 0)
        XCTAssertEqual(driver.headerStartOffsetInFileset, Int(Self.driverEntryFileOffset))
        XCTAssertEqual(driver.imagePath, Self.driverBundleIdentifier)
        XCTAssertEqual(driver.header.fileType, .kextBundle)
        XCTAssertEqual(driver.symbols.map(\.name), ["__ZN15SyntheticDriver10gMetaClassE"])

        // High-half address belonging to another entry must not fall through to the raw address.
        XCTAssertNil(driver.fileOffset(of: Self.kernelEntryAddress))
        XCTAssertEqual(driver.fileOffset(of: Self.driverEntryAddress), Self.driverEntryFileOffset)
    }

    func testPagedChainedFixupsInFileRangeAndChildRebaseDelegation() throws {
        let fileset = try makeFilesetFile()
        let fixups = try XCTUnwrap(fileset.dyldChainedFixups)

        // Page 0 sub-range: should only see the first pointer at 0xC010, not 0xC020 or page 1.
        let firstOnly = fixups.pointers(inFileRange: 0xC000 ..< 0xC018, in: fileset)
        XCTAssertEqual(firstOnly.map(\.offset), [Int(Self.page0FirstSlot)])
        XCTAssertEqual(firstOnly.first?.rebaseTargetRuntimeOffset(for: fileset), Self.page0FirstTargetOffset)

        // Page 1 full range: should only walk page 1 and expose kernel cache rebase metadata.
        let page1Only = fixups.pointers(inFileRange: 0x10000 ..< 0x14000, in: fileset)
        XCTAssertEqual(page1Only.map(\.offset), [Int(Self.page1FirstSlot)])
        let page1Pointer = try XCTUnwrap(page1Only.first)
        XCTAssertEqual(page1Pointer.rebaseTargetRuntimeOffset(for: fileset), Self.page1FirstTargetOffset)
        if case let ._64_kernel_cache(.rebase(rebase)) = page1Pointer.fixupInfo {
            XCTAssertEqual(rebase.cacheLevel, 1)
            XCTAssertEqual(rebase.diversity, 0x1234)
            XCTAssertTrue(rebase.addrDiv)
            XCTAssertTrue(rebase.isAuth)
            XCTAssertEqual(rebase.keyName, "DA")
        } else {
            XCTFail("Expected _64_kernel_cache rebase pointer")
        }

        // Empty range or non-fixup segment range returns empty without error.
        XCTAssertTrue(fixups.pointers(inFileRange: 0x0 ..< 0x4000, in: fileset).isEmpty)
        XCTAssertTrue(fixups.pointers(inFileRange: 0xC000 ..< 0xC000, in: fileset).isEmpty)

        // Child kext delegates resolveRebase / resolveOptionalRebase to parent fileset.
        let driver = try XCTUnwrap(try fileset.filesetMachOFiles().last)
        XCTAssertEqual(driver.resolveRebase(at: Self.page1FirstSlot), Self.page1FirstTargetOffset)
        XCTAssertEqual(driver.resolveOptionalRebase(at: Self.page1FirstSlot), Self.page1FirstTargetOffset)
        XCTAssertNil(driver.resolveOptionalRebase(at: 0x10000))

        // Bit-47 PAC zeroing inside a high-half pointer with top 16 bits == 0xFFFF is still restored.
        XCTAssertEqual(driver.stripPointerTags(of: 0xFFFF_7E00_0700_C000), Self.driverEntryAddress)

        // Negative headerStartOffsetInFileset is rejected rather than reading out of range.
        XCTAssertThrowsError(try MachOFile(
            url: fileset.url,
            imagePath: "bad",
            headerStartOffsetInFileset: -32,
            fileset: fileset
        ))
    }

    func testMultiChainPageAndShortLastPageInFileRange() throws {
        // Build a minimal binary where __DATA_CONST has 1 short page (only 0x200 bytes
        // instead of full 0x4000 page_size) with DYLD_CHAINED_PTR_START_MULTI pointing
        // to an overflow table at index >= page_count (2 separate chains on page 0).
        let textAddress: UInt64 = 0xFFFF_FE00_0700_4000
        let dataConstAddress: UInt64 = 0xFFFF_FE00_0700_8000
        let dataConstFileOffset: UInt64 = 0x4000
        let dataConstFileSize: UInt64 = 0x200 // intentionally shorter than 0x4000 page_size!
        let linkEditAddress: UInt64 = 0xFFFF_FE00_0700_C000
        let linkEditFileOffset: UInt64 = 0x4200
        let linkEditFileSize: UInt64 = 0x200
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditFileSize))

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }
        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }
        func writeSegment64(named name: String, at offset: Int, vmaddr: UInt64, vmsize: UInt64, fileoff: UInt64, filesize: UInt64, prot: Int32) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(vmaddr, at: offset + 24)
            write(vmsize, at: offset + 32)
            write(fileoff, at: offset + 40)
            write(filesize, at: offset + 48)
            write(prot, at: offset + 56)
            write(prot, at: offset + 60)
        }

        let fixupsOffset = Int(linkEditFileOffset)
        write(UInt32(0), at: fixupsOffset + 0)
        write(UInt32(32), at: fixupsOffset + 4)
        write(UInt32(128), at: fixupsOffset + 8)
        write(UInt32(128), at: fixupsOffset + 12)
        write(UInt32(0), at: fixupsOffset + 16)
        write(UInt32(1), at: fixupsOffset + 20)
        write(UInt32(0), at: fixupsOffset + 24)

        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(3), at: startsInImageOffset + 0)
        write(UInt32(0), at: startsInImageOffset + 4)
        write(UInt32(20), at: startsInImageOffset + 8)
        write(UInt32(0), at: startsInImageOffset + 12)

        // page_count = 1; page_start[0] = DYLD_CHAINED_PTR_START_MULTI | 1 (points to overflow index 1!)
        // overflow[1] = 0x10 (chain 1), overflow[2] = DYLD_CHAINED_PTR_START_LAST | 0x80 (chain 2, last)
        // Total size = 22 (header up to page_start) + 3 * 2 = 28 bytes.
        let segStartsOffset = startsInImageOffset + 20
        write(UInt32(28), at: segStartsOffset + 0)
        write(UInt16(0x4000), at: segStartsOffset + 4)
        write(UInt16(8), at: segStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segStartsOffset + 8)
        write(UInt32(0), at: segStartsOffset + 16)
        write(UInt16(1), at: segStartsOffset + 20) // page_count = 1
        write(UInt16(0x8000 | 1), at: segStartsOffset + 22) // page_start[0]: MULTI -> overflow index 1
        write(UInt16(0x10), at: segStartsOffset + 24) // overflow[1]: offset 0x10
        write(UInt16(0x8000 | 0x80), at: segStartsOffset + 26) // overflow[2]: offset 0x80 | LAST

        write(Self.makeKernelCacheRebaseWord(target: 0x1100, next: 0), at: Int(dataConstFileOffset + 0x10))
        write(Self.makeKernelCacheRebaseWord(target: 0x2200, next: 0), at: Int(dataConstFileOffset + 0x80))

        var cursor = 32
        writeSegment64(named: "__TEXT", at: cursor, vmaddr: textAddress, vmsize: 0x4000, fileoff: 0, filesize: 0x4000, prot: 5)
        cursor += 72
        writeSegment64(named: "__DATA_CONST", at: cursor, vmaddr: dataConstAddress, vmsize: 0x4000, fileoff: dataConstFileOffset, filesize: dataConstFileSize, prot: 3)
        cursor += 72
        writeSegment64(named: "__LINKEDIT", at: cursor, vmaddr: linkEditAddress, vmsize: linkEditFileSize, fileoff: linkEditFileOffset, filesize: linkEditFileSize, prot: 1)
        cursor += 72
        write(UInt32(0x8000_0034), at: cursor)
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0xC), at: 12)
        write(UInt32(4), at: 16)
        write(UInt32(cursor - 32), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilesetMultiChainTests-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let file = try MachOFile(url: url)
        let fixups = try XCTUnwrap(file.dyldChainedFixups)
        let pointers = fixups.pointers(inFileRange: dataConstFileOffset ..< (dataConstFileOffset + dataConstFileSize), in: file)
        XCTAssertEqual(pointers.map(\.offset), [Int(dataConstFileOffset + 0x10), Int(dataConstFileOffset + 0x80)])
        XCTAssertEqual(pointers.compactMap { $0.rebaseTargetRuntimeOffset(for: file) }, [0x1100, 0x2200])

        let startsInImage = try XCTUnwrap(fixups.startsInImage)
        let dataConstStarts = try XCTUnwrap(fixups.startsInSegments(of: startsInImage).first { $0.page_count > 0 })
        let fullWalkPointers = fixups.pointers(of: dataConstStarts, in: file)
        XCTAssertEqual(fullWalkPointers.map(\.offset), [Int(dataConstFileOffset + 0x10), Int(dataConstFileOffset + 0x80)])

        let secondPointer = try XCTUnwrap(fixups.pointer(for: dataConstFileOffset + 0x80, in: file))
        XCTAssertEqual(secondPointer.offset, Int(dataConstFileOffset + 0x80))
        XCTAssertEqual(secondPointer.rebaseTargetRuntimeOffset(for: file), 0x2200)
    }

    func testExternalDecompressedFilesetIfConfigured() throws {
        guard let path = ProcessInfo.processInfo.environment["MACHOKIT_TEST_FILESET_PATH"], !path.isEmpty else {
            throw XCTSkip("Set MACHOKIT_TEST_FILESET_PATH to run against a real decompressed MH_FILESET kernelcache.")
        }
        let fileset = try MachOFile(url: URL(fileURLWithPath: path))
        XCTAssertEqual(fileset.header.fileType, .fileset)
        let entries = fileset.filesetEntries
        XCTAssertGreaterThan(entries.count, 100)

        let children = try fileset.filesetMachOFiles()
        XCTAssertEqual(children.count, entries.count)
        let kernel = try XCTUnwrap(children.first { $0.imagePath == "com.apple.kernel" })
        XCTAssertGreaterThan(kernel.symbols.count, 1000)

        let fixups = try XCTUnwrap(fileset.dyldChainedFixups)
        let dataConst = try XCTUnwrap(kernel.segments64.first { $0.segmentName == "__DATA_CONST" })
        let range = dataConst.unsignedFileOffset ..< (dataConst.unsignedFileOffset + dataConst.unsignedFileSize)
        let kernelDataPointers = fixups.pointers(inFileRange: range, in: fileset)
        XCTAssertGreaterThan(kernelDataPointers.count, 100)
    }
}
