import Foundation
import XCTest
@testable import MachOKit

/// Synthetic Mach-O unit tests covering `(__TEXT, __chain_fixups)` fallback
/// parsing and generalized high-half canonical pointer tag stripping in both
/// `MachOFile` and `MachOImage`.
final class SectionChainedFixupsTests: XCTestCase {
    private static let textVirtualMemoryAddress: UInt64 = 0x0000_0000_07FF_C000
    private static let textFileSize: UInt64 = 0x4000

    private static let dataFileOffset: UInt64 = 0x4000
    private static let dataFileSize: UInt64 = 0x4000

    private static let linkEditFileOffset: UInt64 = 0x8000
    private static let linkEditFileSize: UInt64 = 0x1000

    private static let chainFixupsSectionOffset: UInt32 = 0x1000
    private static let chainFixupsPayloadSize: UInt64 = 0x100

    private static let rebaseSlotOffset: UInt64 = dataFileOffset + 0x10
    private static let authRebaseSlotOffset: UInt64 = dataFileOffset + 0x18
    private static let unchainedSlotOffset: UInt64 = dataFileOffset + 0x20
    private static let bindSlotOffset: UInt64 = dataFileOffset + 0x28

    private static let expectedRebaseTarget: UInt64 = 0x1234
    private static let expectedAuthRebaseTarget: UInt64 = 0x2468
    private static let expectedAuthDiversity: UInt64 = 0xBEEF
    private static let expectedBindAddend: UInt64 = 0x18

    private struct SectionFixtureConfiguration {
        var textAddress: UInt64 = SectionChainedFixupsTests.textVirtualMemoryAddress
        var dataAddressOverride: UInt64?
        var headerFileType: UInt32 = UInt32(MH_EXECUTE)
        var headerFlags: UInt32 = 0
        var includeChainFixupsSection: Bool = true
        var sectionAddressOverride: UInt64?
        var sectionOffsetOverride: UInt32?
        var sectionSizeOverride: UInt64?
        var sectionFlags: UInt32 = UInt32(S_REGULAR)
        var sectionSymbolName: String = "_external_symbol"
        var includeLoadCommandFixups: Bool = false
        var loadCommandDataOffsetOverride: UInt32?
        var loadCommandDataSizeOverride: UInt32?
        var loadCommandSymbolName: String = "_from_load_command"
        var truncatedFileLength: Int?
    }

    // MARK: - Pointer & Payload Builders

    private static func makeArm64eUserland24RebaseWord(
        target: UInt64,
        high8: UInt64 = 0,
        next: UInt64
    ) -> UInt64 {
        (target & 0x7FF_FFFF_FFFF)
            | ((high8 & 0xFF) << 43)
            | ((next & 0x7FF) << 51)
    }

    private static func makeArm64eUserland24AuthRebaseWord(
        target: UInt64,
        diversity: UInt64,
        addressDiversity: UInt64,
        key: UInt64,
        next: UInt64
    ) -> UInt64 {
        (target & 0xFFFF_FFFF)
            | ((diversity & 0xFFFF) << 32)
            | ((addressDiversity & 0x1) << 48)
            | ((key & 0x3) << 49)
            | ((next & 0x7FF) << 51)
            | (UInt64(1) << 63)
    }

    private static func makeArm64eUserland24BindWord(
        ordinal: UInt64,
        addend: UInt64,
        next: UInt64
    ) -> UInt64 {
        (ordinal & 0xFF_FFFF)
            | ((addend & 0x7_FFFF) << 32)
            | ((next & 0x7FF) << 51)
            | (UInt64(1) << 62)
    }

    private static func writeLittleEndian<IntegerValue: FixedWidthInteger>(
        _ value: IntegerValue,
        to bytes: inout Data,
        at offset: Int
    ) {
        withUnsafeBytes(of: value.littleEndian) { rawBytes in
            bytes.replaceSubrange(offset ..< offset + rawBytes.count, with: rawBytes)
        }
    }

    private static func storeStructure<StructureValue>(
        _ value: StructureValue,
        to bytes: inout Data,
        at offset: Int
    ) {
        withUnsafeBytes(of: value) { rawBytes in
            bytes.replaceSubrange(offset ..< offset + rawBytes.count, with: rawBytes)
        }
    }

    private static func copyName<TupleField>(
        _ name: String,
        into tupleField: inout TupleField
    ) {
        withUnsafeMutableBytes(of: &tupleField) { destination in
            let utf8Bytes = Array(name.utf8.prefix(destination.count))
            destination.copyBytes(from: utf8Bytes)
        }
    }

    private static func makeChainedFixupsPayload(
        segmentCount: Int,
        dataSegmentIndex: Int,
        pointerFormat: UInt16,
        pageSize: UInt16,
        pageStartOffset: UInt16,
        dataSegmentOffset: UInt64,
        importSymbolName: String
    ) -> Data {
        var payload = Data(count: Int(chainFixupsPayloadSize))

        let startsInImageOffset = 32
        let segmentStartsRelativeOffset = 24
        let segmentStartsOffset = startsInImageOffset + segmentStartsRelativeOffset
        let importsOffset = 96
        let symbolsOffset = 128

        // dyld_chained_fixups_header
        writeLittleEndian(UInt32(0), to: &payload, at: 0) // fixups_version
        writeLittleEndian(UInt32(startsInImageOffset), to: &payload, at: 4)
        writeLittleEndian(UInt32(importsOffset), to: &payload, at: 8)
        writeLittleEndian(UInt32(symbolsOffset), to: &payload, at: 12)
        writeLittleEndian(UInt32(1), to: &payload, at: 16) // imports_count
        writeLittleEndian(UInt32(DYLD_CHAINED_IMPORT), to: &payload, at: 20)
        writeLittleEndian(UInt32(0), to: &payload, at: 24) // symbols_format (uncompressed)

        // dyld_chained_starts_in_image
        writeLittleEndian(UInt32(segmentCount), to: &payload, at: startsInImageOffset)
        for segmentIndex in 0 ..< segmentCount {
            let entryOffset: UInt32 = segmentIndex == dataSegmentIndex
                ? UInt32(segmentStartsRelativeOffset)
                : 0
            writeLittleEndian(entryOffset, to: &payload, at: startsInImageOffset + 4 + segmentIndex * 4)
        }

        // dyld_chained_starts_in_segment
        writeLittleEndian(UInt32(24), to: &payload, at: segmentStartsOffset + 0)
        writeLittleEndian(pageSize, to: &payload, at: segmentStartsOffset + 4)
        writeLittleEndian(pointerFormat, to: &payload, at: segmentStartsOffset + 6)
        writeLittleEndian(dataSegmentOffset, to: &payload, at: segmentStartsOffset + 8)
        writeLittleEndian(UInt32(0), to: &payload, at: segmentStartsOffset + 16)
        writeLittleEndian(UInt16(1), to: &payload, at: segmentStartsOffset + 20)
        writeLittleEndian(pageStartOffset, to: &payload, at: segmentStartsOffset + 22)

        // dyld_chained_import: lib_ordinal = 1, weak_import = 0, name_offset = 1
        let importEntryWord: UInt32 = UInt32(1) | (UInt32(1) << 9)
        writeLittleEndian(importEntryWord, to: &payload, at: importsOffset)

        // Symbol string table (leading NUL at symbolsOffset, name at symbolsOffset + 1)
        let symbolBytes = Array(importSymbolName.utf8)
        payload.replaceSubrange(
            (symbolsOffset + 1) ..< (symbolsOffset + 1 + symbolBytes.count),
            with: symbolBytes
        )

        return payload
    }

    private static func make64BitFixture(
        configuration: SectionFixtureConfiguration = .init()
    ) -> Data {
        let includeLinkEdit = configuration.includeLoadCommandFixups
        let totalSize = includeLinkEdit
            ? Int(linkEditFileOffset + linkEditFileSize)
            : Int(dataFileOffset + dataFileSize)
        var data = Data(count: totalSize)

        let dataAddress = configuration.dataAddressOverride ?? (configuration.textAddress &+ textFileSize)
        let linkEditAddress = dataAddress &+ dataFileSize

        let textSectionCount: UInt32 = configuration.includeChainFixupsSection ? 2 : 1
        let textCommandSize = MemoryLayout<segment_command_64>.size
            + Int(textSectionCount) * MemoryLayout<section_64>.size
        let dataCommandSize = MemoryLayout<segment_command_64>.size
        let linkEditCommandSize = includeLinkEdit ? MemoryLayout<segment_command_64>.size : 0
        let fixupsCommandSize = configuration.includeLoadCommandFixups ? MemoryLayout<linkedit_data_command>.size : 0

        var commandCount: UInt32 = 2
        if includeLinkEdit { commandCount += 1 }
        if configuration.includeLoadCommandFixups { commandCount += 1 }

        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.cpusubtype = CPU_SUBTYPE_ARM64E
        header.filetype = configuration.headerFileType
        header.ncmds = commandCount
        header.sizeofcmds = UInt32(textCommandSize + dataCommandSize + linkEditCommandSize + fixupsCommandSize)
        header.flags = configuration.headerFlags
        storeStructure(header, to: &data, at: 0)

        var commandCursor = MemoryLayout<mach_header_64>.size

        // __TEXT segment
        var textSegment = segment_command_64()
        textSegment.cmd = UInt32(LC_SEGMENT_64)
        textSegment.cmdsize = UInt32(textCommandSize)
        copyName("__TEXT", into: &textSegment.segname)
        textSegment.vmaddr = configuration.textAddress
        textSegment.vmsize = textFileSize
        textSegment.fileoff = 0
        textSegment.filesize = textFileSize
        textSegment.maxprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.initprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.nsects = textSectionCount
        storeStructure(textSegment, to: &data, at: commandCursor)
        commandCursor += MemoryLayout<segment_command_64>.size

        // (__TEXT, __text) placed first so __chain_fixups is not trivially at index 0
        var textSection = section_64()
        copyName("__text", into: &textSection.sectname)
        copyName("__TEXT", into: &textSection.segname)
        textSection.addr = configuration.textAddress &+ 0x400
        textSection.size = 0x100
        textSection.offset = 0x400
        textSection.align = 2
        textSection.flags = UInt32(S_REGULAR)
        storeStructure(textSection, to: &data, at: commandCursor)
        commandCursor += MemoryLayout<section_64>.size

        if configuration.includeChainFixupsSection {
            let sectionOffset = configuration.sectionOffsetOverride ?? chainFixupsSectionOffset
            let sectionSize = configuration.sectionSizeOverride ?? chainFixupsPayloadSize
            let sectionAddress = configuration.sectionAddressOverride ?? (configuration.textAddress &+ UInt64(sectionOffset))

            var chainFixupsSection = section_64()
            copyName("__chain_fixups", into: &chainFixupsSection.sectname)
            copyName("__TEXT", into: &chainFixupsSection.segname)
            chainFixupsSection.addr = sectionAddress
            chainFixupsSection.size = sectionSize
            chainFixupsSection.offset = sectionOffset
            chainFixupsSection.align = 3
            chainFixupsSection.flags = configuration.sectionFlags
            storeStructure(chainFixupsSection, to: &data, at: commandCursor)
            commandCursor += MemoryLayout<section_64>.size
        }

        // __DATA segment
        var dataSegment = segment_command_64()
        dataSegment.cmd = UInt32(LC_SEGMENT_64)
        dataSegment.cmdsize = UInt32(dataCommandSize)
        copyName("__DATA", into: &dataSegment.segname)
        dataSegment.vmaddr = dataAddress
        dataSegment.vmsize = dataFileSize
        dataSegment.fileoff = dataFileOffset
        dataSegment.filesize = dataFileSize
        dataSegment.maxprot = VM_PROT_READ | VM_PROT_WRITE
        dataSegment.initprot = VM_PROT_READ | VM_PROT_WRITE
        dataSegment.nsects = 0
        storeStructure(dataSegment, to: &data, at: commandCursor)
        commandCursor += MemoryLayout<segment_command_64>.size

        if includeLinkEdit {
            var linkEditSegment = segment_command_64()
            linkEditSegment.cmd = UInt32(LC_SEGMENT_64)
            linkEditSegment.cmdsize = UInt32(linkEditCommandSize)
            copyName("__LINKEDIT", into: &linkEditSegment.segname)
            linkEditSegment.vmaddr = linkEditAddress
            linkEditSegment.vmsize = linkEditFileSize
            linkEditSegment.fileoff = linkEditFileOffset
            linkEditSegment.filesize = linkEditFileSize
            linkEditSegment.maxprot = VM_PROT_READ
            linkEditSegment.initprot = VM_PROT_READ
            linkEditSegment.nsects = 0
            storeStructure(linkEditSegment, to: &data, at: commandCursor)
            commandCursor += MemoryLayout<segment_command_64>.size
        }

        if configuration.includeLoadCommandFixups {
            var fixupsCommand = linkedit_data_command()
            fixupsCommand.cmd = UInt32(LC_DYLD_CHAINED_FIXUPS)
            fixupsCommand.cmdsize = UInt32(MemoryLayout<linkedit_data_command>.size)
            fixupsCommand.dataoff = configuration.loadCommandDataOffsetOverride ?? UInt32(linkEditFileOffset)
            fixupsCommand.datasize = configuration.loadCommandDataSizeOverride ?? UInt32(chainFixupsPayloadSize)
            storeStructure(fixupsCommand, to: &data, at: commandCursor)
        }

        let segmentCount = includeLinkEdit ? 3 : 2

        // Write (__TEXT, __chain_fixups) payload when it fits inside the fixture buffer
        let sectionPayloadOffset = Int(chainFixupsSectionOffset)
        let sectionPayload = makeChainedFixupsPayload(
            segmentCount: segmentCount,
            dataSegmentIndex: 1,
            pointerFormat: UInt16(DYLD_CHAINED_PTR_ARM64E_USERLAND24),
            pageSize: 0x4000,
            pageStartOffset: 0x10,
            dataSegmentOffset: dataFileOffset,
            importSymbolName: configuration.sectionSymbolName
        )
        data.replaceSubrange(
            sectionPayloadOffset ..< (sectionPayloadOffset + sectionPayload.count),
            with: sectionPayload
        )

        if configuration.includeLoadCommandFixups {
            let linkEditPayload = makeChainedFixupsPayload(
                segmentCount: segmentCount,
                dataSegmentIndex: 1,
                pointerFormat: UInt16(DYLD_CHAINED_PTR_ARM64E_USERLAND24),
                pageSize: 0x4000,
                pageStartOffset: 0x10,
                dataSegmentOffset: dataFileOffset,
                importSymbolName: configuration.loadCommandSymbolName
            )
            let linkEditOffset = Int(linkEditFileOffset)
            data.replaceSubrange(
                linkEditOffset ..< (linkEditOffset + linkEditPayload.count),
                with: linkEditPayload
            )
        }

        // Write 3-element ARM64E_USERLAND24 chain (8-byte stride) into __DATA:
        //   0x4010 -> unauthenticated rebase (next = 1 -> +8 bytes -> 0x4018)
        //   0x4018 -> authenticated rebase   (next = 2 -> +16 bytes -> 0x4028)
        //   0x4028 -> bind24 ordinal 0       (next = 0 -> end)
        writeLittleEndian(
            makeArm64eUserland24RebaseWord(target: expectedRebaseTarget, next: 1),
            to: &data,
            at: Int(rebaseSlotOffset)
        )
        writeLittleEndian(
            makeArm64eUserland24AuthRebaseWord(
                target: expectedAuthRebaseTarget,
                diversity: expectedAuthDiversity,
                addressDiversity: 1,
                key: 2,
                next: 2
            ),
            to: &data,
            at: Int(authRebaseSlotOffset)
        )
        writeLittleEndian(
            makeArm64eUserland24BindWord(ordinal: 0, addend: expectedBindAddend, next: 0),
            to: &data,
            at: Int(bindSlotOffset)
        )

        if let truncatedFileLength = configuration.truncatedFileLength {
            return data.prefix(truncatedFileLength)
        }
        return data
    }

    private static func make32BitFixture(importSymbolName: String = "_arm32_symbol") -> Data {
        let textAddress: UInt32 = 0x4000
        let textSize: UInt32 = 0x4000
        let dataAddress: UInt32 = 0x8000
        let dataOffset: UInt32 = 0x4000
        let dataSize: UInt32 = 0x4000
        let sectionOffset: UInt32 = 0x1000

        var data = Data(count: Int(dataOffset + dataSize))

        let textCommandSize = MemoryLayout<segment_command>.size + MemoryLayout<section>.size
        let dataCommandSize = MemoryLayout<segment_command>.size

        var header = mach_header()
        header.magic = UInt32(MH_MAGIC)
        header.cputype = CPU_TYPE_ARM
        header.cpusubtype = 0
        header.filetype = UInt32(MH_EXECUTE)
        header.ncmds = 2
        header.sizeofcmds = UInt32(textCommandSize + dataCommandSize)
        header.flags = 0
        storeStructure(header, to: &data, at: 0)

        var commandCursor = MemoryLayout<mach_header>.size

        var textSegment = segment_command()
        textSegment.cmd = UInt32(LC_SEGMENT)
        textSegment.cmdsize = UInt32(textCommandSize)
        copyName("__TEXT", into: &textSegment.segname)
        textSegment.vmaddr = textAddress
        textSegment.vmsize = textSize
        textSegment.fileoff = 0
        textSegment.filesize = textSize
        textSegment.maxprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.initprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.nsects = 1
        storeStructure(textSegment, to: &data, at: commandCursor)
        commandCursor += MemoryLayout<segment_command>.size

        var chainFixupsSection = section()
        copyName("__chain_fixups", into: &chainFixupsSection.sectname)
        copyName("__TEXT", into: &chainFixupsSection.segname)
        chainFixupsSection.addr = textAddress + sectionOffset
        chainFixupsSection.size = UInt32(chainFixupsPayloadSize)
        chainFixupsSection.offset = sectionOffset
        chainFixupsSection.align = 3
        chainFixupsSection.flags = UInt32(S_REGULAR)
        storeStructure(chainFixupsSection, to: &data, at: commandCursor)
        commandCursor += MemoryLayout<section>.size

        var dataSegment = segment_command()
        dataSegment.cmd = UInt32(LC_SEGMENT)
        dataSegment.cmdsize = UInt32(dataCommandSize)
        copyName("__DATA", into: &dataSegment.segname)
        dataSegment.vmaddr = dataAddress
        dataSegment.vmsize = dataSize
        dataSegment.fileoff = dataOffset
        dataSegment.filesize = dataSize
        dataSegment.maxprot = VM_PROT_READ | VM_PROT_WRITE
        dataSegment.initprot = VM_PROT_READ | VM_PROT_WRITE
        dataSegment.nsects = 0
        storeStructure(dataSegment, to: &data, at: commandCursor)

        let payload = makeChainedFixupsPayload(
            segmentCount: 2,
            dataSegmentIndex: 1,
            pointerFormat: UInt16(DYLD_CHAINED_PTR_32),
            pageSize: 0x1000,
            pageStartOffset: 0x10,
            dataSegmentOffset: UInt64(dataOffset),
            importSymbolName: importSymbolName
        )
        data.replaceSubrange(
            Int(sectionOffset) ..< (Int(sectionOffset) + payload.count),
            with: payload
        )

        // DYLD_CHAINED_PTR_32 rebase: target = vmaddr (textAddress + 0x1234), next = 0, bind = 0
        let rebaseWord32: UInt32 = (textAddress + 0x1234) & 0x03FF_FFFF
        writeLittleEndian(rebaseWord32, to: &data, at: Int(dataOffset) + 0x10)

        return data
    }

    private static func makeFilesetWithChildSectionChainedFixups() -> Data {
        let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_0000
        let childOffset: UInt64 = 0x4000
        let childAddress: UInt64 = outerTextAddress + childOffset
        let childSegmentSize: UInt64 = 0x4000
        let childSectionOffset: UInt32 = UInt32(childOffset) + 0x1000
        let childIdentifier = "com.example.synthetic.child"

        var data = Data(count: Int(childOffset + childSegmentSize))

        let identifierByteCount = childIdentifier.utf8.count + 1
        let filesetEntryCommandSize = (MemoryLayout<fileset_entry_command>.size + identifierByteCount + 7) & ~7
        let outerTextCommandSize = MemoryLayout<segment_command_64>.size + MemoryLayout<section_64>.size

        var outerHeader = mach_header_64()
        outerHeader.magic = UInt32(MH_MAGIC_64)
        outerHeader.cputype = CPU_TYPE_ARM64
        outerHeader.cpusubtype = CPU_SUBTYPE_ARM64E
        outerHeader.filetype = UInt32(MH_FILESET)
        outerHeader.ncmds = 2
        outerHeader.sizeofcmds = UInt32(outerTextCommandSize + filesetEntryCommandSize)
        storeStructure(outerHeader, to: &data, at: 0)

        var outerCursor = MemoryLayout<mach_header_64>.size
        var outerTextSegment = segment_command_64()
        outerTextSegment.cmd = UInt32(LC_SEGMENT_64)
        outerTextSegment.cmdsize = UInt32(outerTextCommandSize)
        copyName("__TEXT", into: &outerTextSegment.segname)
        outerTextSegment.vmaddr = outerTextAddress
        outerTextSegment.vmsize = childOffset + childSegmentSize
        outerTextSegment.fileoff = 0
        outerTextSegment.filesize = childOffset + childSegmentSize
        outerTextSegment.maxprot = VM_PROT_READ | VM_PROT_EXECUTE
        outerTextSegment.initprot = VM_PROT_READ | VM_PROT_EXECUTE
        outerTextSegment.nsects = 1
        storeStructure(outerTextSegment, to: &data, at: outerCursor)
        outerCursor += MemoryLayout<segment_command_64>.size

        var outerSection = section_64()
        copyName("__chain_fixups", into: &outerSection.sectname)
        copyName("__TEXT", into: &outerSection.segname)
        outerSection.addr = outerTextAddress + 0x1000
        outerSection.size = chainFixupsPayloadSize
        outerSection.offset = 0x1000
        outerSection.align = 3
        outerSection.flags = UInt32(S_REGULAR)
        storeStructure(outerSection, to: &data, at: outerCursor)
        outerCursor += MemoryLayout<section_64>.size

        var entryCommand = fileset_entry_command()
        entryCommand.cmd = UInt32(LC_FILESET_ENTRY)
        entryCommand.cmdsize = UInt32(filesetEntryCommandSize)
        entryCommand.vmaddr = childAddress
        entryCommand.fileoff = childOffset
        entryCommand.entry_id.offset = UInt32(MemoryLayout<fileset_entry_command>.size)
        storeStructure(entryCommand, to: &data, at: outerCursor)
        let identifierBytes = Array(childIdentifier.utf8)
        let identifierStart = outerCursor + MemoryLayout<fileset_entry_command>.size
        data.replaceSubrange(identifierStart ..< (identifierStart + identifierBytes.count), with: identifierBytes)

        let outerPayload = makeChainedFixupsPayload(
            segmentCount: 1,
            dataSegmentIndex: 0,
            pointerFormat: UInt16(DYLD_CHAINED_PTR_ARM64E_USERLAND24),
            pageSize: 0x4000,
            pageStartOffset: 0x10,
            dataSegmentOffset: 0,
            importSymbolName: "_outer_fileset_symbol"
        )
        data.replaceSubrange(0x1000 ..< (0x1000 + outerPayload.count), with: outerPayload)

        // Child Mach-O at childOffset with its own (__TEXT, __chain_fixups) section
        let childTextCommandSize = MemoryLayout<segment_command_64>.size + MemoryLayout<section_64>.size
        var childHeader = mach_header_64()
        childHeader.magic = UInt32(MH_MAGIC_64)
        childHeader.cputype = CPU_TYPE_ARM64
        childHeader.cpusubtype = CPU_SUBTYPE_ARM64E
        childHeader.filetype = UInt32(MH_EXECUTE)
        childHeader.ncmds = 1
        childHeader.sizeofcmds = UInt32(childTextCommandSize)
        storeStructure(childHeader, to: &data, at: Int(childOffset))

        var childCursor = Int(childOffset) + MemoryLayout<mach_header_64>.size
        var childTextSegment = segment_command_64()
        childTextSegment.cmd = UInt32(LC_SEGMENT_64)
        childTextSegment.cmdsize = UInt32(childTextCommandSize)
        copyName("__TEXT", into: &childTextSegment.segname)
        childTextSegment.vmaddr = childAddress
        childTextSegment.vmsize = childSegmentSize
        childTextSegment.fileoff = childOffset
        childTextSegment.filesize = childSegmentSize
        childTextSegment.maxprot = VM_PROT_READ | VM_PROT_EXECUTE
        childTextSegment.initprot = VM_PROT_READ | VM_PROT_EXECUTE
        childTextSegment.nsects = 1
        storeStructure(childTextSegment, to: &data, at: childCursor)
        childCursor += MemoryLayout<segment_command_64>.size

        var childSection = section_64()
        copyName("__chain_fixups", into: &childSection.sectname)
        copyName("__TEXT", into: &childSection.segname)
        childSection.addr = childAddress + 0x1000
        childSection.size = chainFixupsPayloadSize
        childSection.offset = childSectionOffset
        childSection.align = 3
        childSection.flags = UInt32(S_REGULAR)
        storeStructure(childSection, to: &data, at: childCursor)

        let childPayload = makeChainedFixupsPayload(
            segmentCount: 1,
            dataSegmentIndex: 0,
            pointerFormat: UInt16(DYLD_CHAINED_PTR_ARM64E_USERLAND24),
            pageSize: 0x4000,
            pageStartOffset: 0x10,
            dataSegmentOffset: childOffset,
            importSymbolName: "_child_fileset_symbol"
        )
        let childPayloadStart = Int(childSectionOffset)
        data.replaceSubrange(childPayloadStart ..< (childPayloadStart + childPayload.count), with: childPayload)

        return data
    }

    private func writeTemporaryFixture(_ data: Data, prefix: String = "SectionChainedFixupsTests") throws -> URL {
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try data.write(to: temporaryURL)
        addTeardownBlock { try? FileManager.default.removeItem(at: temporaryURL) }
        return temporaryURL
    }

    private func withMachOImage(
        from data: Data,
        body: (MachOImage) throws -> Void
    ) throws {
        try data.withUnsafeBytes { rawBuffer in
            let baseAddress = try XCTUnwrap(rawBuffer.baseAddress)
            let image = MachOImage(ptr: baseAddress.assumingMemoryBound(to: mach_header.self))
            try body(image)
        }
    }

    // MARK: - Tests

    func testSectionChainedFixupsFallbackDecodesArm64eUserland24InFileAndImage() throws {
        let data = Self.make64BitFixture()
        let url = try writeTemporaryFixture(data)

        // File-backed MachOFile path
        let file = try MachOFile(url: url)
        XCTAssertNil(file.loadCommands.dyldChainedFixups)

        let fileFixups = try XCTUnwrap(file.dyldChainedFixups)
        let fileHeader = try XCTUnwrap(fileFixups.header)
        XCTAssertEqual(fileHeader.fixups_version, 0)
        XCTAssertEqual(fileHeader.imports_count, 1)
        XCTAssertEqual(fileHeader.importsFormat, .general)
        XCTAssertEqual(fileHeader.symbolsFormat, .uncompressed)

        let fileStartsInImage = try XCTUnwrap(fileFixups.startsInImage)
        let fileStartsInSegments = fileFixups.startsInSegments(of: fileStartsInImage)
        XCTAssertEqual(fileStartsInSegments.count, 2)
        XCTAssertTrue(fileFixups.pages(of: fileStartsInSegments[0]).isEmpty)
        XCTAssertEqual(fileStartsInSegments[1].pointerFormat, .arm64e_userland24)
        XCTAssertEqual(fileFixups.pages(of: fileStartsInSegments[1]).count, 1)

        let walkedPointers = fileFixups.pointers(of: fileStartsInSegments[1], in: file)
        XCTAssertEqual(
            walkedPointers.map(\.offset),
            [Int(Self.rebaseSlotOffset), Int(Self.authRebaseSlotOffset), Int(Self.bindSlotOffset)]
        )

        // Slot 0: unauthenticated ARM64E_USERLAND24 rebase
        XCTAssertEqual(file.resolveRebase(at: Self.rebaseSlotOffset), Self.expectedRebaseTarget)
        XCTAssertEqual(file.resolveOptionalRebase(at: Self.rebaseSlotOffset), Self.expectedRebaseTarget)
        XCTAssertNil(file.resolveBind(at: Self.rebaseSlotOffset))

        // Slot 1: authenticated ARM64E_USERLAND24 rebase
        XCTAssertEqual(file.resolveRebase(at: Self.authRebaseSlotOffset), Self.expectedAuthRebaseTarget)
        if case let .arm64e_userland24(.authRebase(authRebase)) = walkedPointers[1].fixupInfo {
            XCTAssertTrue(authRebase.isAuth)
            XCTAssertEqual(authRebase.target, Int(Self.expectedAuthRebaseTarget))
            XCTAssertEqual(authRebase.layout.diversity, Self.expectedAuthDiversity)
            XCTAssertEqual(authRebase.layout.addrDiv, 1)
            XCTAssertEqual(authRebase.keyName, "DA")
        } else {
            XCTFail("Expected ARM64E_USERLAND24 authRebase pointer at second chain slot")
        }

        // Unchained slot between slot 1 and slot 2 must not resolve
        XCTAssertNil(file.resolveRebase(at: Self.unchainedSlotOffset))
        XCTAssertNil(file.resolveBind(at: Self.unchainedSlotOffset))

        // Slot 2: ARM64E_USERLAND24 bind24
        XCTAssertNil(file.resolveRebase(at: Self.bindSlotOffset))
        let resolvedBind = try XCTUnwrap(file.resolveBind(at: Self.bindSlotOffset))
        XCTAssertEqual(resolvedBind.addend, Self.expectedBindAddend)
        XCTAssertEqual(resolvedBind.0.info.libraryOrdinal, 1)
        XCTAssertFalse(resolvedBind.0.info.isWeakImport)
        XCTAssertEqual(fileFixups.symbolName(for: resolvedBind.0.info.nameOffset), "_external_symbol")

        // Memory-backed MachOImage path
        try withMachOImage(from: data) { image in
            XCTAssertNil(image.loadCommands.dyldChainedFixups)
            let imageFixups = try XCTUnwrap(image.dyldChainedFixups)
            XCTAssertEqual(imageFixups.dyldChainedFixupsSize, Int(Self.chainFixupsPayloadSize))

            let imageHeader = try XCTUnwrap(imageFixups.header)
            XCTAssertEqual(imageHeader.fixups_version, 0)
            XCTAssertEqual(imageHeader.imports_count, 1)
            XCTAssertEqual(imageHeader.importsFormat, .general)
            XCTAssertEqual(imageHeader.symbolsFormat, .uncompressed)

            let imageStartsInImage = try XCTUnwrap(imageFixups.startsInImage)
            let imageStartsInSegments = imageFixups.startsInSegments(of: imageStartsInImage)
            XCTAssertEqual(imageStartsInSegments.count, 2)
            XCTAssertTrue(imageFixups.pages(of: imageStartsInSegments[0]).isEmpty)
            XCTAssertEqual(imageStartsInSegments[1].pointerFormat, .arm64e_userland24)
            XCTAssertEqual(imageFixups.pages(of: imageStartsInSegments[1]).count, 1)

            let imageImport = try XCTUnwrap(imageFixups.imports.first)
            XCTAssertEqual(imageFixups.symbolName(for: imageImport.info.nameOffset), "_external_symbol")
        }
    }

    func testSectionChainedFixupsFallbackSupportsNonZeroHeaderOffsetHighHalfAddressAnd32Bit() throws {
        // Fat-slice non-zero headerStartOffset on MachOFile
        let sliceData = Self.make64BitFixture()
        let sliceOffset = 0x4000
        var containerData = Data(count: sliceOffset)
        containerData.append(sliceData)
        let containerURL = try writeTemporaryFixture(containerData, prefix: "SectionChainedFixupsFatSlice")

        let slicedFile = try MachOFile(url: containerURL, headerStartOffset: sliceOffset)
        XCTAssertEqual(slicedFile.resolveRebase(at: Self.rebaseSlotOffset), Self.expectedRebaseTarget)
        XCTAssertEqual(slicedFile.resolveRebase(at: Self.authRebaseSlotOffset), Self.expectedAuthRebaseTarget)

        // High-half virtual address (> Int.max) must not trap on MachOImage or MachOFile
        var highHalfConfiguration = SectionFixtureConfiguration()
        highHalfConfiguration.textAddress = 0xFFFF_FE00_0700_4000
        highHalfConfiguration.sectionSymbolName = "_high_half_symbol"
        let highHalfData = Self.make64BitFixture(configuration: highHalfConfiguration)
        let highHalfURL = try writeTemporaryFixture(highHalfData, prefix: "SectionChainedFixupsHighHalf")

        let highHalfFile = try MachOFile(url: highHalfURL)
        let highHalfFileFixups = try XCTUnwrap(highHalfFile.dyldChainedFixups)
        let highHalfFileImport = try XCTUnwrap(highHalfFileFixups.imports.first)
        XCTAssertEqual(highHalfFileFixups.symbolName(for: highHalfFileImport.info.nameOffset), "_high_half_symbol")
        XCTAssertEqual(highHalfFile.resolveRebase(at: Self.rebaseSlotOffset), Self.expectedRebaseTarget)

        try withMachOImage(from: highHalfData) { highHalfImage in
            let highHalfImageFixups = try XCTUnwrap(highHalfImage.dyldChainedFixups)
            let highHalfImageImport = try XCTUnwrap(highHalfImageFixups.imports.first)
            XCTAssertEqual(highHalfImageFixups.symbolName(for: highHalfImageImport.info.nameOffset), "_high_half_symbol")
        }

        // 32-bit Mach-O (__TEXT, __chain_fixups) on both MachOFile and MachOImage
        let data32 = Self.make32BitFixture(importSymbolName: "_arm32_symbol")
        let url32 = try writeTemporaryFixture(data32, prefix: "SectionChainedFixups32Bit")

        let file32 = try MachOFile(url: url32)
        XCTAssertFalse(file32.is64Bit)
        let fixups32File = try XCTUnwrap(file32.dyldChainedFixups)
        let import32File = try XCTUnwrap(fixups32File.imports.first)
        XCTAssertEqual(fixups32File.symbolName(for: import32File.info.nameOffset), "_arm32_symbol")
        XCTAssertEqual(file32.resolveRebase(at: 0x4010), 0x1234)

        try withMachOImage(from: data32) { image32 in
            XCTAssertFalse(image32.is64Bit)
            let fixups32Image = try XCTUnwrap(image32.dyldChainedFixups)
            let starts32 = fixups32Image.startsInSegments(of: fixups32Image.startsInImage)
            XCTAssertEqual(starts32.count, 2)
            XCTAssertEqual(starts32[1].pointerFormat, ._32)
            let import32Image = try XCTUnwrap(fixups32Image.imports.first)
            XCTAssertEqual(fixups32Image.symbolName(for: import32Image.info.nameOffset), "_arm32_symbol")
        }
    }

    func testLoadCommandChainedFixupsTakesPrecedenceOverSectionFallback() throws {
        var configuration = SectionFixtureConfiguration()
        configuration.includeChainFixupsSection = true
        configuration.sectionSymbolName = "_from_section_fallback"
        configuration.includeLoadCommandFixups = true
        configuration.loadCommandSymbolName = "_from_load_command"

        let data = Self.make64BitFixture(configuration: configuration)
        let url = try writeTemporaryFixture(data, prefix: "SectionChainedFixupsPrecedence")

        let file = try MachOFile(url: url)
        let fileFixups = try XCTUnwrap(file.dyldChainedFixups)
        let fileImport = try XCTUnwrap(fileFixups.imports.first)
        XCTAssertEqual(fileFixups.symbolName(for: fileImport.info.nameOffset), "_from_load_command")

        try withMachOImage(from: data) { image in
            let imageFixups = try XCTUnwrap(image.dyldChainedFixups)
            let imageImport = try XCTUnwrap(imageFixups.imports.first)
            XCTAssertEqual(imageFixups.symbolName(for: imageImport.info.nameOffset), "_from_load_command")
        }

        // When LC_DYLD_CHAINED_FIXUPS is present with an invalid/empty range,
        // do not silently fall back to (__TEXT, __chain_fixups).
        var invalidLoadCommandConfiguration = configuration
        invalidLoadCommandConfiguration.loadCommandDataOffsetOverride = UInt32(Self.linkEditFileOffset + Self.linkEditFileSize + 0x10)
        invalidLoadCommandConfiguration.loadCommandDataSizeOverride = 0
        let invalidLoadCommandData = Self.make64BitFixture(configuration: invalidLoadCommandConfiguration)
        let invalidLoadCommandURL = try writeTemporaryFixture(invalidLoadCommandData, prefix: "SectionChainedFixupsInvalidPrimary")

        let invalidPrimaryFile = try MachOFile(url: invalidLoadCommandURL)
        XCTAssertNil(invalidPrimaryFile.dyldChainedFixups)

        try withMachOImage(from: invalidLoadCommandData) { invalidPrimaryImage in
            XCTAssertNil(invalidPrimaryImage.dyldChainedFixups)
        }
    }

    func testSectionChainedFixupsReturnsNilWhenMissingTooSmallZerofillOrOutOfBounds() throws {
        // 1. Missing (__TEXT, __chain_fixups) section
        var missingConfiguration = SectionFixtureConfiguration()
        missingConfiguration.includeChainFixupsSection = false
        let missingData = Self.make64BitFixture(configuration: missingConfiguration)
        let missingURL = try writeTemporaryFixture(missingData, prefix: "SectionChainedFixupsMissing")
        XCTAssertNil(try MachOFile(url: missingURL).dyldChainedFixups)
        try withMachOImage(from: missingData) { XCTAssertNil($0.dyldChainedFixups) }

        // 2. Section smaller than dyld_chained_fixups_header (28 bytes)
        for undersizedLength in [UInt64(0), UInt64(DyldChainedFixupsHeader.layoutSize - 1)] {
            var smallConfiguration = SectionFixtureConfiguration()
            smallConfiguration.sectionSizeOverride = undersizedLength
            let smallData = Self.make64BitFixture(configuration: smallConfiguration)
            let smallURL = try writeTemporaryFixture(smallData, prefix: "SectionChainedFixupsTooSmall")
            XCTAssertNil(try MachOFile(url: smallURL).dyldChainedFixups)
            try withMachOImage(from: smallData) { XCTAssertNil($0.dyldChainedFixups) }
        }

        // 3. Zerofill section type (S_ZEROFILL)
        var zerofillConfiguration = SectionFixtureConfiguration()
        zerofillConfiguration.sectionFlags = UInt32(S_ZEROFILL)
        let zerofillData = Self.make64BitFixture(configuration: zerofillConfiguration)
        let zerofillURL = try writeTemporaryFixture(zerofillData, prefix: "SectionChainedFixupsZerofill")
        XCTAssertNil(try MachOFile(url: zerofillURL).dyldChainedFixups)
        try withMachOImage(from: zerofillData) { XCTAssertNil($0.dyldChainedFixups) }

        // 4. Section offset/address overlapping the Mach-O header (offset 0) or load commands
        for overlapOffset in [UInt32(0), UInt32(MemoryLayout<mach_header_64>.size)] {
            var headerOverlapConfiguration = SectionFixtureConfiguration()
            headerOverlapConfiguration.sectionOffsetOverride = overlapOffset
            headerOverlapConfiguration.sectionAddressOverride = Self.textVirtualMemoryAddress + UInt64(overlapOffset)
            let headerOverlapData = Self.make64BitFixture(configuration: headerOverlapConfiguration)
            let headerOverlapURL = try writeTemporaryFixture(headerOverlapData, prefix: "SectionChainedFixupsHeaderOverlap")
            XCTAssertNil(try MachOFile(url: headerOverlapURL).dyldChainedFixups)
            try withMachOImage(from: headerOverlapData) { XCTAssertNil($0.dyldChainedFixups) }
        }

        // 5. Section extending beyond __TEXT segment bounds
        var pastSegmentConfiguration = SectionFixtureConfiguration()
        pastSegmentConfiguration.sectionOffsetOverride = UInt32(Self.textFileSize - 0x20)
        pastSegmentConfiguration.sectionAddressOverride = Self.textVirtualMemoryAddress + Self.textFileSize - 0x20
        pastSegmentConfiguration.sectionSizeOverride = 0x100
        let pastSegmentData = Self.make64BitFixture(configuration: pastSegmentConfiguration)
        let pastSegmentURL = try writeTemporaryFixture(pastSegmentData, prefix: "SectionChainedFixupsPastSegment")
        XCTAssertNil(try MachOFile(url: pastSegmentURL).dyldChainedFixups)
        try withMachOImage(from: pastSegmentData) { XCTAssertNil($0.dyldChainedFixups) }

        // 6. Section within __TEXT declared filesize, but backing file is truncated on disk
        var truncatedConfiguration = SectionFixtureConfiguration()
        truncatedConfiguration.truncatedFileLength = Int(Self.chainFixupsSectionOffset) + 0x40
        let truncatedData = Self.make64BitFixture(configuration: truncatedConfiguration)
        let truncatedURL = try writeTemporaryFixture(truncatedData, prefix: "SectionChainedFixupsTruncated")
        XCTAssertNil(try MachOFile(url: truncatedURL).dyldChainedFixups)

        // 7. Overflowing section sizes must return nil without trapping
        for overflowingSize in [UInt64.max, UInt64(Int.max)] {
            var overflowConfiguration = SectionFixtureConfiguration()
            overflowConfiguration.sectionSizeOverride = overflowingSize
            let overflowData = Self.make64BitFixture(configuration: overflowConfiguration)
            let overflowURL = try writeTemporaryFixture(overflowData, prefix: "SectionChainedFixupsOverflow")
            XCTAssertNil(try MachOFile(url: overflowURL).dyldChainedFixups)
            try withMachOImage(from: overflowData) { XCTAssertNil($0.dyldChainedFixups) }
        }
    }

    func testSectionChainedFixupsDoesNotInterfereWithDyldCacheOrFilesetImages() throws {
        // 1. MachOFile opened as a dyld shared cache image (headerStartOffsetInCache > 0)
        let cacheCandidateData = Self.make64BitFixture()
        let cacheOffset = 0x4000
        var cacheBackingData = Data(count: cacheOffset)
        cacheBackingData.append(cacheCandidateData)
        let cacheURL = try writeTemporaryFixture(cacheBackingData, prefix: "SectionChainedFixupsDyldCacheOffset")

        let dyldCacheFile = try MachOFile(
            url: cacheURL,
            imagePath: "/usr/lib/libSynthetic.dylib",
            headerStartOffset: 0,
            headerStartOffsetInCache: cacheOffset
        )
        XCTAssertTrue(dyldCacheFile.isLoadedFromDyldCache)
        XCTAssertTrue(dyldCacheFile.sections64.contains { $0.sectionName == "__chain_fixups" })
        XCTAssertNil(dyldCacheFile.dyldChainedFixups)

        // 2. MachOFile & MachOImage marked MH_DYLIB_IN_CACHE
        var inCacheConfiguration = SectionFixtureConfiguration()
        inCacheConfiguration.headerFileType = UInt32(MH_DYLIB)
        inCacheConfiguration.headerFlags = UInt32(MH_DYLIB_IN_CACHE)
        let inCacheData = Self.make64BitFixture(configuration: inCacheConfiguration)
        let inCacheURL = try writeTemporaryFixture(inCacheData, prefix: "SectionChainedFixupsInCacheFlag")

        let inCacheFile = try MachOFile(url: inCacheURL)
        XCTAssertTrue(inCacheFile.header.isInDyldCache)
        XCTAssertNil(inCacheFile.dyldChainedFixups)
        try withMachOImage(from: inCacheData) { inCacheImage in
            XCTAssertTrue(inCacheImage.header.isInDyldCache)
            XCTAssertNil(inCacheImage.dyldChainedFixups)
        }

        // 3. Outer MH_FILESET and embedded child loaded from a fileset
        let filesetData = Self.makeFilesetWithChildSectionChainedFixups()
        let filesetURL = try writeTemporaryFixture(filesetData, prefix: "SectionChainedFixupsFileset")

        let fileset = try MachOFile(url: filesetURL)
        XCTAssertEqual(fileset.header.fileType, .fileset)
        XCTAssertTrue(fileset.sections64.contains { $0.sectionName == "__chain_fixups" })
        XCTAssertNil(fileset.dyldChainedFixups)

        try withMachOImage(from: filesetData) { filesetImage in
            XCTAssertEqual(filesetImage.header.fileType, .fileset)
            XCTAssertTrue(filesetImage.sections64.contains { $0.sectionName == "__chain_fixups" })
            XCTAssertNil(filesetImage.dyldChainedFixups)
        }

        let childFiles = try fileset.filesetMachOFiles()
        XCTAssertEqual(childFiles.count, 1)
        let child = try XCTUnwrap(childFiles.first)
        XCTAssertTrue(child.isLoadedFromFileset)
        XCTAssertTrue(child.sections64.contains { $0.sectionName == "__chain_fixups" })
        XCTAssertNil(child.dyldChainedFixups)
    }

    func testHighHalf22BitCanonicalMaskRestoresBits42Through63() throws {
        // Preloaded kernel with T1SZ == 22 (42-bit VA, canonical base 0xFFFF_FC00_0000_0000).
        let textAddress: UInt64 = 0xFFFF_FC00_0000_4000
        let dataSlotAddress: UInt64 = 0xFFFF_FC00_0000_8010

        var preloadConfiguration = SectionFixtureConfiguration()
        preloadConfiguration.textAddress = textAddress
        preloadConfiguration.headerFileType = UInt32(MH_PRELOAD)
        preloadConfiguration.includeChainFixupsSection = false

        let preloadData = Self.make64BitFixture(configuration: preloadConfiguration)
        let preloadURL = try writeTemporaryFixture(preloadData, prefix: "HighHalf22BitCanonicalMask")
        let preloadFile = try MachOFile(url: preloadURL)

        func verify22BitStripping<MachO: MachORepresentable>(in machO: MachO) {
            // PAC-signed pointers with bit 55 == 1 and zero/mixed bits in 42...46
            // must restore all bits 42...63 to 1 while preserving bits 0...41.
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0000_0000_4000), textAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_8000_0000_4000), textAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_A400_0000_4000), textAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_8000_0000_8010), dataSlotAddress)

            // Bits 40 and 41 belong to the 42-bit virtual address and must not be clobbered.
            XCTAssertEqual(machO.stripPointerTags(of: 0x9380_0112_3456_7890), 0xFFFF_FD12_3456_7890)
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0212_3456_7890), 0xFFFF_FE12_3456_7890)

            // Already-canonical high-half pointer and low-half (bit 55 == 0) pointer stay intact.
            XCTAssertEqual(machO.stripPointerTags(of: textAddress), textAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0x0000_0001_0000_4000), 0x0000_0001_0000_4000)
        }

        verify22BitStripping(in: preloadFile)
        XCTAssertEqual(preloadFile.fileOffset(of: 0xA280_0000_0000_4000), 0)
        XCTAssertEqual(preloadFile.fileOffset(of: 0xFFFF_8000_0000_8010), Self.dataFileOffset + 0x10)
        try withMachOImage(from: preloadData) { preloadImage in
            verify22BitStripping(in: preloadImage)
        }

        // Even when another segment sits in 0xFFFF_FE00_... ahead of a 0xFFFF_FC00_... segment,
        // the lowest high-half segment governs the 22-bit canonical mask.
        var mixedSegmentsConfiguration = SectionFixtureConfiguration()
        mixedSegmentsConfiguration.textAddress = 0xFFFF_FE00_0000_0000
        mixedSegmentsConfiguration.dataAddressOverride = 0xFFFF_FC00_0000_0000
        mixedSegmentsConfiguration.headerFileType = UInt32(MH_PRELOAD)
        mixedSegmentsConfiguration.includeChainFixupsSection = false

        let mixedSegmentsData = Self.make64BitFixture(configuration: mixedSegmentsConfiguration)
        let mixedSegmentsURL = try writeTemporaryFixture(mixedSegmentsData, prefix: "HighHalf22BitMixedSegments")
        let mixedSegmentsFile = try MachOFile(url: mixedSegmentsURL)
        XCTAssertEqual(mixedSegmentsFile.stripPointerTags(of: 0xA280_0000_0000_0000), 0xFFFF_FC00_0000_0000)
        XCTAssertEqual(mixedSegmentsFile.fileOffset(of: 0xA280_0000_0000_0000), Self.dataFileOffset)
        try withMachOImage(from: mixedSegmentsData) { mixedSegmentsImage in
            XCTAssertEqual(mixedSegmentsImage.stripPointerTags(of: 0xA280_0000_0000_0000), 0xFFFF_FC00_0000_0000)
        }
    }

    func testHighHalfCanonicalMaskPreservesMacOS17BitIOS25BitOtherWidthsAndUserland() throws {
        // 1. macOS arm64e kernel (segments at 0xFFFF_FE00_... with 23 leading 1-bits,
        //    but T1SZ_BOOT == 17 -> canonical mask must remain 0xFFFF_8000_0000_0000).
        let macOSTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
        var macOSConfiguration = SectionFixtureConfiguration()
        macOSConfiguration.textAddress = macOSTextAddress
        macOSConfiguration.includeChainFixupsSection = false
        let macOSData = Self.make64BitFixture(configuration: macOSConfiguration)
        let macOSURL = try writeTemporaryFixture(macOSData, prefix: "HighHalfMacOS17Bit")
        let macOSFile = try MachOFile(url: macOSURL)

        func verifyMacOS17Bit<MachO: MachORepresentable>(in machO: MachO) {
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_7E00_0700_4000), macOSTextAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_7E00_0700_4000), macOSTextAddress)
            // Canonical 47-bit addresses below 0xFFFF_FE00_0000_0000 must NOT have bits 41...46 forced to 1.
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_8000_1234_5678), 0xFFFF_8000_1234_5678)
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0000_1234_5678), 0xFFFF_8000_1234_5678)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_ED00_0000_1000), 0xFFFF_ED00_0000_1000)
        }

        verifyMacOS17Bit(in: macOSFile)
        XCTAssertNil(macOSFile.fileOffset(of: 0xFFFF_8000_0700_4000))
        try withMachOImage(from: macOSData) { verifyMacOS17Bit(in: $0) }

        // 2. iOS arm64e kernel (segments at 0xFFFF_FFF0_... with 28 leading 1-bits,
        //    clamped to T1SZ_BOOT == 25 -> canonical mask 0xFFFF_FF80_0000_0000).
        let iosTextAddress: UInt64 = 0xFFFF_FFF0_0700_4000
        var iosConfiguration = SectionFixtureConfiguration()
        iosConfiguration.textAddress = iosTextAddress
        iosConfiguration.includeChainFixupsSection = false
        let iosData = Self.make64BitFixture(configuration: iosConfiguration)
        let iosURL = try writeTemporaryFixture(iosData, prefix: "HighHalfIOS25Bit")
        let iosFile = try MachOFile(url: iosURL)

        func verifyIOS25Bit<MachO: MachORepresentable>(in machO: MachO) {
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0070_0700_4000), iosTextAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_AA70_0700_4000), iosTextAddress)
            // Canonical 39-bit addresses below 0xFFFF_FFF0_0000_0000 must NOT have bits 36...38 forced to 1.
            XCTAssertEqual(machO.stripPointerTags(of: 0xFFFF_FF80_1234_5678), 0xFFFF_FF80_1234_5678)
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0000_1234_5678), 0xFFFF_FF80_1234_5678)
        }

        verifyIOS25Bit(in: iosFile)
        XCTAssertNil(iosFile.fileOffset(of: 0xFFFF_FF80_0700_4000))
        try withMachOImage(from: iosData) { verifyIOS25Bit(in: $0) }

        // 3. Generalized 16-bit (48-bit VA) and 24-bit (40-bit VA) high-half prefixes.
        var fortyEightBitConfiguration = SectionFixtureConfiguration()
        fortyEightBitConfiguration.textAddress = 0xFFFF_0000_0000_4000
        fortyEightBitConfiguration.includeChainFixupsSection = false
        let fortyEightBitData = Self.make64BitFixture(configuration: fortyEightBitConfiguration)
        let fortyEightBitURL = try writeTemporaryFixture(fortyEightBitData, prefix: "HighHalf16Bit")
        let fortyEightBitFile = try MachOFile(url: fortyEightBitURL)
        XCTAssertEqual(fortyEightBitFile.stripPointerTags(of: 0xA280_0000_0000_4000), 0xFFFF_0000_0000_4000)
        XCTAssertEqual(fortyEightBitFile.fileOffset(of: 0xA280_0000_0000_4000), 0)

        var fortyBitConfiguration = SectionFixtureConfiguration()
        fortyBitConfiguration.textAddress = 0xFFFF_FF00_0000_4000
        fortyBitConfiguration.includeChainFixupsSection = false
        let fortyBitData = Self.make64BitFixture(configuration: fortyBitConfiguration)
        let fortyBitURL = try writeTemporaryFixture(fortyBitData, prefix: "HighHalf24Bit")
        let fortyBitFile = try MachOFile(url: fortyBitURL)
        XCTAssertEqual(fortyBitFile.stripPointerTags(of: 0xA280_0000_0000_4000), 0xFFFF_FF00_0000_4000)
        XCTAssertEqual(fortyBitFile.stripPointerTags(of: 0xA280_0080_0000_4000), 0xFFFF_FF80_0000_4000)
        XCTAssertEqual(fortyBitFile.fileOffset(of: 0xA280_0000_0000_4000), 0)

        // 4. Userland low-half 64-bit binary must keep stripping high PAC/tag bits instead of sign-extending.
        var userlandConfiguration = SectionFixtureConfiguration()
        userlandConfiguration.includeChainFixupsSection = false
        let userlandData = Self.make64BitFixture(configuration: userlandConfiguration)
        let userlandURL = try writeTemporaryFixture(userlandData, prefix: "LowHalfUserland")
        let userlandFile = try MachOFile(url: userlandURL)

        func verifyUserland<MachO: MachORepresentable>(in machO: MachO) {
            XCTAssertEqual(machO.stripPointerTags(of: 0xA280_0000_07FF_C000), Self.textVirtualMemoryAddress)
            XCTAssertEqual(machO.stripPointerTags(of: 0x8000_0001_0000_4000), 0x0000_0001_0000_4000)
        }

        verifyUserland(in: userlandFile)
        XCTAssertEqual(userlandFile.fileOffset(of: 0xA280_0000_07FF_C000), 0)
        try withMachOImage(from: userlandData) { verifyUserland(in: $0) }
    }

    func testMachOImageSectionFallbackReturnsNilWhenTextSegmentHasNonZeroFileOffset() throws {
        // Construct a 64-bit Mach-O where a preceding __HEADER segment owns fileoff 0
        // and __TEXT starts at fileoff 0x4000 with (__TEXT, __chain_fixups) at fileoff 0x5000.
        let headerSegmentSize: UInt64 = 0x4000
        let textSegmentSize: UInt64 = 0x4000
        let totalSize = Int(headerSegmentSize + textSegmentSize)
        var data = Data(count: totalSize)

        let headerSegmentCommandSize = MemoryLayout<segment_command_64>.size
        let textSegmentCommandSize = MemoryLayout<segment_command_64>.size + MemoryLayout<section_64>.size

        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.cpusubtype = CPU_SUBTYPE_ARM64E
        header.filetype = UInt32(MH_EXECUTE)
        header.ncmds = 2
        header.sizeofcmds = UInt32(headerSegmentCommandSize + textSegmentCommandSize)
        Self.storeStructure(header, to: &data, at: 0)

        var cursor = MemoryLayout<mach_header_64>.size

        var headerSegment = segment_command_64()
        headerSegment.cmd = UInt32(LC_SEGMENT_64)
        headerSegment.cmdsize = UInt32(headerSegmentCommandSize)
        Self.copyName("__HEADER", into: &headerSegment.segname)
        headerSegment.vmaddr = Self.textVirtualMemoryAddress
        headerSegment.vmsize = headerSegmentSize
        headerSegment.fileoff = 0
        headerSegment.filesize = headerSegmentSize
        headerSegment.maxprot = VM_PROT_READ
        headerSegment.initprot = VM_PROT_READ
        headerSegment.nsects = 0
        Self.storeStructure(headerSegment, to: &data, at: cursor)
        cursor += headerSegmentCommandSize

        let shiftedTextAddress = Self.textVirtualMemoryAddress + headerSegmentSize
        let payload = Self.makeChainedFixupsPayload(
            segmentCount: 2,
            dataSegmentIndex: 1,
            pointerFormat: UInt16(DYLD_CHAINED_PTR_ARM64E_USERLAND24),
            pageSize: 0x4000,
            pageStartOffset: 0x10,
            dataSegmentOffset: headerSegmentSize,
            importSymbolName: "_shifted_text_symbol"
        )

        var textSegment = segment_command_64()
        textSegment.cmd = UInt32(LC_SEGMENT_64)
        textSegment.cmdsize = UInt32(textSegmentCommandSize)
        Self.copyName("__TEXT", into: &textSegment.segname)
        textSegment.vmaddr = shiftedTextAddress
        textSegment.vmsize = textSegmentSize
        textSegment.fileoff = headerSegmentSize
        textSegment.filesize = textSegmentSize
        textSegment.maxprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.initprot = VM_PROT_READ | VM_PROT_EXECUTE
        textSegment.nsects = 1
        Self.storeStructure(textSegment, to: &data, at: cursor)
        cursor += MemoryLayout<segment_command_64>.size

        var section = section_64()
        Self.copyName("__chain_fixups", into: &section.sectname)
        Self.copyName("__TEXT", into: &section.segname)
        section.addr = shiftedTextAddress + 0x1000
        section.size = UInt64(payload.count)
        section.offset = UInt32(headerSegmentSize + 0x1000)
        section.align = 3
        section.flags = UInt32(S_REGULAR)
        Self.storeStructure(section, to: &data, at: cursor)

        let payloadStart = Int(headerSegmentSize + 0x1000)
        data.replaceSubrange(payloadStart ..< (payloadStart + payload.count), with: payload)

        // MachOFile uses section.unsignedOffset and resolves the payload cleanly.
        let fileURL = try writeTemporaryFixture(data, prefix: "ShiftedTextSegment")
        let file = try MachOFile(url: fileURL)
        let fileFixups = try XCTUnwrap(file.dyldChainedFixups)
        XCTAssertEqual(fileFixups.header?.imports_count, 1)

        // MachOImage assumes ptr is the base of __TEXT (fileoff == 0); when __TEXT has
        // a non-zero fileoff, it must return nil rather than silently slicing __HEADER memory.
        try withMachOImage(from: data) { image in
            XCTAssertNil(image.dyldChainedFixups)
        }
    }
}
