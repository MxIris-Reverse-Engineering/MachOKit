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
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32
        ) {
            write(UInt32(0x19), at: offset) // LC_SEGMENT_64
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
            write(UInt32(0), at: offset + 64)
        }

        func writeFilesetEntry(
            identifier: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            fileOffset: UInt64
        ) -> Int {
            let stringBytes = identifier.utf8.count + 1
            let rawSize = 32 + stringBytes
            let commandSize = (rawSize + 7) & ~7
            write(UInt32(0x8000_0035), at: offset) // LC_FILESET_ENTRY
            write(UInt32(commandSize), at: offset + 4)
            write(virtualMemoryAddress, at: offset + 8)
            write(fileOffset, at: offset + 16)
            write(UInt32(32), at: offset + 24) // entry_id.offset
            write(UInt32(0), at: offset + 28) // reserved
            writeString(identifier, at: offset + 32)
            return commandSize
        }

        // Linkedit layout (at 0x14000):
        //   0x14000: kernel nlist_64 (16 bytes)
        //   0x14010: driver nlist_64 (16 bytes)
        //   0x14040: shared string table
        //   0x14100: LC_DYLD_CHAINED_FIXUPS payload
        let kernelSymbolOffset = Int(linkEditFileOffset)
        let driverSymbolOffset = Int(linkEditFileOffset) + 16
        let stringTableOffset = Int(linkEditFileOffset) + 0x40
        let fixupsOffset = Int(linkEditFileOffset) + 0x100

        // Shared string table: "\0__ZN8OSObject10gMetaClassE\0__ZN15SyntheticDriver10gMetaClassE\0"
        let kernelSymbolName = "__ZN8OSObject10gMetaClassE"
        let driverSymbolName = "__ZN15SyntheticDriver10gMetaClassE"
        let kernelStringIndex = 1
        let driverStringIndex = kernelStringIndex + kernelSymbolName.utf8.count + 1
        writeString(kernelSymbolName, at: stringTableOffset + kernelStringIndex)
        writeString(driverSymbolName, at: stringTableOffset + driverStringIndex)
        let stringTableSize = driverStringIndex + driverSymbolName.utf8.count + 1

        // kernel nlist_64
        write(UInt32(kernelStringIndex), at: kernelSymbolOffset)
        write(UInt8(0x0F), at: kernelSymbolOffset + 4) // N_SECT | N_EXT
        write(UInt8(1), at: kernelSymbolOffset + 5)
        write(dataConstAddress + 0x10, at: kernelSymbolOffset + 8)

        // driver nlist_64
        write(UInt32(driverStringIndex), at: driverSymbolOffset)
        write(UInt8(0x0F), at: driverSymbolOffset + 4)
        write(UInt8(1), at: driverSymbolOffset + 5)
        write(dataConstAddress + 0x4018, at: driverSymbolOffset + 8)

        // Chained fixups payload at fixupsOffset:
        // dyld_chained_fixups_header (28 bytes)
        write(UInt32(0), at: fixupsOffset + 0) // fixups_version
        write(UInt32(32), at: fixupsOffset + 4) // starts_offset
        write(UInt32(128), at: fixupsOffset + 8) // imports_offset
        write(UInt32(128), at: fixupsOffset + 12) // symbols_offset
        write(UInt32(0), at: fixupsOffset + 16) // imports_count
        write(UInt32(1), at: fixupsOffset + 20) // imports_format
        write(UInt32(0), at: fixupsOffset + 24) // symbols_format

        // dyld_chained_starts_in_image at fixupsOffset + 32 (3 segments: __TEXT, __DATA_CONST, __LINKEDIT)
        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(3), at: startsInImageOffset + 0) // seg_count = 3
        write(UInt32(0), at: startsInImageOffset + 4) // seg[0] (__TEXT): no fixups
        write(UInt32(20), at: startsInImageOffset + 8) // seg[1] (__DATA_CONST): offset 20 from startsInImage
        write(UInt32(0), at: startsInImageOffset + 12) // seg[2] (__LINKEDIT): no fixups

        // dyld_chained_starts_in_segment at startsInImageOffset + 20
        let segmentStartsOffset = startsInImageOffset + 20
        write(UInt32(26), at: segmentStartsOffset + 0) // size
        write(UInt16(0x4000), at: segmentStartsOffset + 4) // page_size = 16 KiB
        write(UInt16(8), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segmentStartsOffset + 8) // segment_offset = 0xC000
        write(UInt32(0), at: segmentStartsOffset + 16) // max_valid_pointer
        write(UInt16(2), at: segmentStartsOffset + 20) // page_count = 2
        write(UInt16(0x10), at: segmentStartsOffset + 22) // page_start[0] = 0x10 -> 0xC010
        write(UInt16(0x18), at: segmentStartsOffset + 24) // page_start[1] = 0x18 -> 0x10018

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
            virtualMemoryAddress: outerTextAddress,
            virtualMemorySize: 0xC000,
            fileOffset: 0,
            fileSize: 0xC000,
            protection: 5
        )
        cursor += 72
        writeSegment64(
            named: "__DATA_CONST",
            at: cursor,
            virtualMemoryAddress: dataConstAddress,
            virtualMemorySize: dataConstSize,
            fileOffset: dataConstFileOffset,
            fileSize: dataConstSize,
            protection: 3
        )
        cursor += 72
        writeSegment64(
            named: "__LINKEDIT",
            at: cursor,
            virtualMemoryAddress: linkEditAddress,
            virtualMemorySize: linkEditFileSize,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditFileSize,
            protection: 1
        )
        cursor += 72
        // LC_DYLD_CHAINED_FIXUPS
        write(UInt32(0x8000_0034), at: cursor)
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16
        cursor += writeFilesetEntry(
            identifier: kernelBundleIdentifier,
            at: cursor,
            virtualMemoryAddress: kernelEntryAddress,
            fileOffset: kernelEntryFileOffset
        )
        cursor += writeFilesetEntry(
            identifier: driverBundleIdentifier,
            at: cursor,
            virtualMemoryAddress: driverEntryAddress,
            fileOffset: driverEntryFileOffset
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
            textVirtualMemoryAddress: UInt64,
            textFileOffset: UInt64,
            dataVirtualMemoryAddress: UInt64,
            dataFileOffset: UInt64,
            symbolTableOffset: Int
        ) {
            var childCursor = entryOffset + 32
            writeSegment64(
                named: "__TEXT",
                at: childCursor,
                virtualMemoryAddress: textVirtualMemoryAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textFileOffset,
                fileSize: 0x4000,
                protection: 5
            )
            childCursor += 72
            writeSegment64(
                named: "__DATA_CONST",
                at: childCursor,
                virtualMemoryAddress: dataVirtualMemoryAddress,
                virtualMemorySize: 0x4000,
                fileOffset: dataFileOffset,
                fileSize: 0x4000,
                protection: 3
            )
            childCursor += 72
            writeSegment64(
                named: "__LINKEDIT",
                at: childCursor,
                virtualMemoryAddress: linkEditAddress,
                virtualMemorySize: linkEditFileSize,
                fileOffset: linkEditFileOffset,
                fileSize: linkEditFileSize,
                protection: 1
            )
            childCursor += 72
            // LC_SYMTAB (file offsets relative to outer fileset 0)
            write(UInt32(0x2), at: childCursor)
            write(UInt32(24), at: childCursor + 4)
            write(UInt32(symbolTableOffset), at: childCursor + 8)
            write(UInt32(1), at: childCursor + 12)
            write(UInt32(stringTableOffset), at: childCursor + 16)
            write(UInt32(stringTableSize), at: childCursor + 20)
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
            textVirtualMemoryAddress: kernelEntryAddress,
            textFileOffset: kernelEntryFileOffset,
            dataVirtualMemoryAddress: dataConstAddress,
            dataFileOffset: dataConstFileOffset,
            symbolTableOffset: kernelSymbolOffset
        )
        writeChildMachO(
            at: Int(driverEntryFileOffset),
            fileType: 0xB, // MH_KEXT_BUNDLE
            textVirtualMemoryAddress: driverEntryAddress,
            textFileOffset: driverEntryFileOffset,
            dataVirtualMemoryAddress: dataConstAddress + 0x4000,
            dataFileOffset: dataConstFileOffset + 0x4000,
            symbolTableOffset: driverSymbolOffset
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
        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32
        ) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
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
        let segmentStartsOffset = startsInImageOffset + 20
        write(UInt32(28), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(8), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segmentStartsOffset + 8)
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(1), at: segmentStartsOffset + 20) // page_count = 1
        write(UInt16(0x8000 | 1), at: segmentStartsOffset + 22) // page_start[0]: MULTI -> overflow index 1
        write(UInt16(0x10), at: segmentStartsOffset + 24) // overflow[1]: offset 0x10
        write(UInt16(0x8000 | 0x80), at: segmentStartsOffset + 26) // overflow[2]: offset 0x80 | LAST

        write(Self.makeKernelCacheRebaseWord(target: 0x1100, next: 0), at: Int(dataConstFileOffset + 0x10))
        write(Self.makeKernelCacheRebaseWord(target: 0x2200, next: 0), at: Int(dataConstFileOffset + 0x80))

        var cursor = 32
        writeSegment64(named: "__TEXT", at: cursor, virtualMemoryAddress: textAddress, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        cursor += 72
        writeSegment64(named: "__DATA_CONST", at: cursor, virtualMemoryAddress: dataConstAddress, virtualMemorySize: 0x4000, fileOffset: dataConstFileOffset, fileSize: dataConstFileSize, protection: 3)
        cursor += 72
        writeSegment64(named: "__LINKEDIT", at: cursor, virtualMemoryAddress: linkEditAddress, virtualMemorySize: linkEditFileSize, fileOffset: linkEditFileOffset, fileSize: linkEditFileSize, protection: 1)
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

        let secondPointer = try XCTUnwrap(fixups.pointer(forFileOffset: dataConstFileOffset + 0x80, in: file))
        XCTAssertEqual(secondPointer.offset, Int(dataConstFileOffset + 0x80))
        XCTAssertEqual(secondPointer.rebaseTargetRuntimeOffset(for: file), 0x2200)
    }

    func testHighHalf39BitIOSKernelPointerAuthenticationRestoresCanonicalBits() throws {
        // iOS arm64e kernels use T1SZ_BOOT == 25 (39-bit VA, canonical mask 0xFFFF_FF80_0000_0000).
        let textAddress: UInt64 = 0xFFFF_FFF0_0700_4000
        var bytes = [UInt8](repeating: 0, count: 0x4000)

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

        write(UInt32(0x19), at: 32)
        write(UInt32(72), at: 36)
        writeString("__TEXT", at: 40)
        write(textAddress, at: 56)
        write(UInt64(0x4000), at: 64)
        write(UInt64(0), at: 72)
        write(UInt64(0x4000), at: 80)
        write(Int32(5), at: 88)
        write(Int32(5), at: 92)

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0x2), at: 12)
        write(UInt32(1), at: 16)
        write(UInt32(72), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilesetIOS39BitPACTests-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let file = try MachOFile(url: url)
        // Simulate PAC-signed pointers with bits 39..46 carrying non-canonical zeros while bit 55 == 1.
        // Low 39 bits of textAddress (0xFFFF_FFF0_0700_4000) are 0x0070_0700_4000.
        let low39Bits: UInt64 = textAddress & 0x0000_007F_FFFF_FFFF
        let signedPointer: UInt64 = low39Bits | (UInt64(1) << 55) | 0xA200_0000_0000_0000
        let signedWithFFFFTop16: UInt64 = low39Bits | 0xFFFF_AA00_0000_0000
        XCTAssertEqual(file.stripPointerTags(of: signedPointer), textAddress)
        XCTAssertEqual(file.stripPointerTags(of: signedWithFFFFTop16), textAddress)
    }

    func testChainedFixupsAfterZeroFillBSSTailUseSegmentFileOffsetNotVMOffset() throws {
        // Mirrors standalone arm64e kernels (e.g. kernel.release.t6000) where __DATA carries a
        // zero-fill BSS tail (vmsize > filesize), shifting subsequent __BOOTDATA's VM segment_offset
        // ahead of its on-disk fileoff.
        let textAddress: UInt64 = 0xFFFF_FE00_0700_4000
        let dataAddress: UInt64 = textAddress + 0x4000
        let dataFileOffset: UInt64 = 0x4000
        let dataFileSize: UInt64 = 0x4000
        let dataVirtualMemorySize: UInt64 = 0x10000 // 0xC000-byte zero-fill BSS tail!
        let bootDataAddress: UInt64 = dataAddress + dataVirtualMemorySize // textAddress + 0x14000
        let bootDataVMOffset: UInt64 = bootDataAddress - textAddress      // 0x14000 (segment_offset!)
        let bootDataFileOffset: UInt64 = 0x8000                           // differs from 0x14000 by 0xC000!
        let bootDataFileSize: UInt64 = 0x4000
        let decoySegmentAddress: UInt64 = bootDataAddress + 0x4000
        let decoyFileOffset: UInt64 = 0xC000
        let decoyFileSize: UInt64 = 0xC000                                // spans file offset 0x14000!
        let linkEditAddress: UInt64 = decoySegmentAddress + decoyFileSize
        let linkEditFileOffset: UInt64 = 0x18000
        let linkEditFileSize: UInt64 = 0x2000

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
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32
        ) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
        }

        // Write real chained pointers into __BOOTDATA at file offsets 0x8010 (rebase) and 0x8018 (bind).
        // Format 7 = DYLD_CHAINED_PTR_ARM64E_KERNEL (stride 4).
        let expectedRuntimeOffset: UInt64 = 0x14048
        let rebaseWord: UInt64 = (UInt64(2) << 51) | expectedRuntimeOffset // next = 2 (+8 bytes -> 0x8018)
        let bindWord: UInt64 = (UInt64(1) << 62) | UInt64(0)               // bind ordinal 0, next = 0
        write(rebaseWord, at: Int(bootDataFileOffset + 0x10))
        write(bindWord, at: Int(bootDataFileOffset + 0x18))

        // Write decoy non-zero garbage at file offset 0x14010 (equal to bootDataVMOffset + 0x10)
        // so reading at segment_offset instead of fileoff would decode bogus values.
        write(UInt64(0xDEAD_BEEF_CAFE_0001), at: Int(bootDataVMOffset + 0x10))

        let fixupsOffset = Int(linkEditFileOffset)
        let importSymbolName = "_external_kernel_symbol"
        write(UInt32(0), at: fixupsOffset + 0)    // fixups_version
        write(UInt32(32), at: fixupsOffset + 4)   // starts_offset
        write(UInt32(128), at: fixupsOffset + 8)  // imports_offset
        write(UInt32(160), at: fixupsOffset + 12) // symbols_offset
        write(UInt32(1), at: fixupsOffset + 16)   // imports_count
        write(UInt32(1), at: fixupsOffset + 20)   // DYLD_CHAINED_IMPORT
        write(UInt32(0), at: fixupsOffset + 24)   // symbols_format

        // Segments: 0=__TEXT, 1=__DATA (BSS tail), 2=__BOOTDATA (has fixups), 3=__CTF (decoy), 4=__LINKEDIT
        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(5), at: startsInImageOffset + 0)
        write(UInt32(0), at: startsInImageOffset + 4)
        write(UInt32(0), at: startsInImageOffset + 8)
        write(UInt32(24), at: startsInImageOffset + 12) // seg[2] = __BOOTDATA
        write(UInt32(0), at: startsInImageOffset + 16)
        write(UInt32(0), at: startsInImageOffset + 20)

        let segmentStartsOffset = startsInImageOffset + 24
        write(UInt32(24), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(7), at: segmentStartsOffset + 6)        // DYLD_CHAINED_PTR_ARM64E_KERNEL
        write(bootDataVMOffset, at: segmentStartsOffset + 8) // VM offset 0x14000 != fileoff 0x8000!
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(1), at: segmentStartsOffset + 20)
        write(UInt16(0x10), at: segmentStartsOffset + 22)

        write((UInt32(1) << 9) | UInt32(1), at: fixupsOffset + 128) // ordinal 0: name_offset = 1, lib_ordinal = 1
        writeString(importSymbolName, at: fixupsOffset + 161)

        var cursor = 32
        writeSegment64(named: "__TEXT", at: cursor, virtualMemoryAddress: textAddress, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        cursor += 72
        writeSegment64(named: "__DATA", at: cursor, virtualMemoryAddress: dataAddress, virtualMemorySize: dataVirtualMemorySize, fileOffset: dataFileOffset, fileSize: dataFileSize, protection: 3)
        cursor += 72
        writeSegment64(named: "__BOOTDATA", at: cursor, virtualMemoryAddress: bootDataAddress, virtualMemorySize: bootDataFileSize, fileOffset: bootDataFileOffset, fileSize: bootDataFileSize, protection: 3)
        cursor += 72
        writeSegment64(named: "__CTF", at: cursor, virtualMemoryAddress: decoySegmentAddress, virtualMemorySize: decoyFileSize, fileOffset: decoyFileOffset, fileSize: decoyFileSize, protection: 1)
        cursor += 72
        writeSegment64(named: "__LINKEDIT", at: cursor, virtualMemoryAddress: linkEditAddress, virtualMemorySize: linkEditFileSize, fileOffset: linkEditFileOffset, fileSize: linkEditFileSize, protection: 1)
        cursor += 72
        write(UInt32(0x8000_0034), at: cursor)
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(256), at: cursor + 12)
        cursor += 16

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0x2), at: 12) // MH_EXECUTE
        write(UInt32(6), at: 16)
        write(UInt32(cursor - 32), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChainedFixupsAfterBSSTailTests-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let file = try MachOFile(url: url)
        let fixups = try XCTUnwrap(file.dyldChainedFixups)
        let startsInImage = try XCTUnwrap(fixups.startsInImage)
        let bootDataStarts = try XCTUnwrap(fixups.startsInSegments(of: startsInImage).first { $0.page_count > 0 })

        let fullWalk = fixups.pointers(of: bootDataStarts, in: file)
        // A fixup states where it is in memory, whichever way it was found.
        XCTAssertEqual(fullWalk.map(\.offset), [Int(bootDataVMOffset + 0x10), Int(bootDataVMOffset + 0x18)])
        XCTAssertEqual(fullWalk[0].rebaseTargetRuntimeOffset(for: file), expectedRuntimeOffset)

        let rangedWalk = fixups.pointers(inFileRange: bootDataFileOffset ..< (bootDataFileOffset + bootDataFileSize), in: file)
        XCTAssertEqual(rangedWalk.map(\.offset), [Int(bootDataVMOffset + 0x10), Int(bootDataVMOffset + 0x18)])
        let secondOnly = fixups.pointers(inFileRange: bootDataFileOffset + 0x18 ..< bootDataFileOffset + 0x20, in: file)
        XCTAssertEqual(secondOnly.map(\.offset), [Int(bootDataVMOffset + 0x18)])

        XCTAssertEqual(file.resolveRebase(at: bootDataFileOffset + 0x10), expectedRuntimeOffset)
        let resolvedBind = try XCTUnwrap(file.resolveBind(at: bootDataFileOffset + 0x18))
        XCTAssertEqual(fixups.symbolName(for: resolvedBind.0.info.nameOffset), importSymbolName)

        // The VM offset (0x14010) sits inside __CTF on disk and must NOT match __BOOTDATA's fixups.
        XCTAssertNil(fixups.pointer(forFileOffset: bootDataVMOffset + 0x10, in: file))
        XCTAssertNil(file.resolveRebase(at: bootDataVMOffset + 0x10))

        // The three ways to name one slot find the same fixup.
        let slotOffset = Int(bootDataVMOffset + 0x10)
        XCTAssertEqual(fixups.pointer(for: bootDataVMOffset + 0x10, in: file)?.offset, slotOffset)
        XCTAssertEqual(fixups.pointer(forFileOffset: bootDataFileOffset + 0x10, in: file)?.offset, slotOffset)
        XCTAssertEqual(fixups.pointer(forUnslidAddress: bootDataAddress + 0x10, in: file)?.offset, slotOffset)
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

        // The walk of the pages in the range finds what walking everything does there.
        let baseAddress = try XCTUnwrap(fileset.preferredLoadAddress)
        let offsetsInRange = fixups.startsInSegments(of: fixups.startsInImage)
            .flatMap { fixups.pointers(of: $0, in: fileset) }
            .map(\.offset)
            .filter { offset in
                fileset.fileOffset(of: baseAddress + UInt64(offset)).map(range.contains) ?? false
            }
        XCTAssertEqual(kernelDataPointers.map(\.offset), offsetsInRange)
        for pointer in kernelDataPointers.prefix(100) {
            let fileOffset = try XCTUnwrap(fileset.fileOffset(of: baseAddress + UInt64(pointer.offset)))
            XCTAssertEqual(fixups.pointer(forFileOffset: fileOffset, in: fileset)?.offset, pointer.offset)
        }
    }
}
