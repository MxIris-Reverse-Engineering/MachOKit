import XCTest
@_spi(Support) @testable import MachOKit
import MachOKitC

/// Reading a Mach-O file whose load commands, section headers or symbol table
/// hold a damaged count, size or offset.
///
/// The file opens: its header and the size of its load commands are whole. A
/// number behind them is not, and the reader took it at its word: it read past
/// the string table, past the load command or past the file, or converted a
/// value to `Int` that does not fit. What such a number leads to is now read
/// as far as the file really goes, and as empty where it leads nowhere.
///
/// Before the fix most of these tests stopped the test process instead of
/// failing, so to see them fail run them one at a time.
final class DamagedMachOFileTests: XCTestCase {
    // MARK: - Fixture

    /// A 64-bit object-like image with one of everything the tests damage.
    private enum Layout {
        static let commandsOffset = 32

        static let textSegment = commandsOffset
        static let textSection = textSegment + 72
        static let cStringSection = textSection + 80
        static let uStringSection = cStringSection + 80
        static let lazyPointerSection = uStringSection + 80
        static let textSegmentSize = 72 + 4 * 80

        static let linkEditSegment = textSegment + textSegmentSize
        static let symbolTable = linkEditSegment + 72
        static let dynamicSymbolTable = symbolTable + 24
        static let buildVersion = dynamicSymbolTable + 80
        static let buildTool = buildVersion + 24
        static let linkerOption = buildTool + 8
        static let note = linkerOption + 24
        static let dyldInfo = note + 40
        static let commandsEnd = dyldInfo + 48

        static let textSectionOffset = 0x1000
        static let cStringOffset = 0x1100
        static let uStringOffset = 0x1200
        static let lazyPointerOffset = 0x1300
        static let relocationOffset = 0x1400
        static let noteOffset = 0x1500

        static let linkEditOffset = 0x2000
        static let symbolOffset = linkEditOffset
        static let indirectSymbolOffset = linkEditOffset + 0x40
        static let rebaseOffset = linkEditOffset + 0x50
        static let bindOffset = linkEditOffset + 0x60
        static let stringTableOffset = linkEditOffset + 0x80
        static let stringTableSize = 0x10
        /// Text right behind the string table, still in the file.
        static let strayTextOffset = stringTableOffset + stringTableSize
        static let linkEditSize = 0x100
        static let fileSize = linkEditOffset + linkEditSize
    }

    private static let imageBase: UInt64 = 0x1_0000_0000

    private struct Image {
        var bytes = [UInt8](repeating: 0, count: Layout.fileSize)

        mutating func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                bytes.replaceSubrange(offset ..< offset + source.count, with: source)
            }
        }

        mutating func write(_ text: String, at offset: Int) {
            bytes.replaceSubrange(offset ..< offset + text.utf8.count, with: text.utf8)
        }

        mutating func writeSegment(
            named name: String,
            at offset: Int,
            size: Int,
            fileOffset: Int,
            fileSize: Int,
            numberOfSections: UInt32
        ) {
            write(UInt32(LC_SEGMENT_64), at: offset)
            write(UInt32(size), at: offset + 4)
            write(name, at: offset + 8)
            write(DamagedMachOFileTests.imageBase + UInt64(fileOffset), at: offset + 24)
            write(UInt64(fileSize), at: offset + 32) // vmsize
            write(UInt64(fileOffset), at: offset + 40)
            write(UInt64(fileSize), at: offset + 48)
            write(Int32(5), at: offset + 56) // maxprot
            write(Int32(5), at: offset + 60) // initprot
            write(numberOfSections, at: offset + 64)
        }

        mutating func writeSection(
            named name: String,
            at offset: Int,
            fileOffset: Int,
            size: Int,
            flags: UInt32
        ) {
            write(name, at: offset)
            write("__TEXT", at: offset + 16)
            write(DamagedMachOFileTests.imageBase + UInt64(fileOffset), at: offset + 32)
            write(UInt64(size), at: offset + 40)
            write(UInt32(fileOffset), at: offset + 48)
            write(flags, at: offset + 64)
        }
    }

    private static func makeImage() -> Image {
        var image = Image()

        // mach_header_64
        image.write(UInt32(MH_MAGIC_64), at: 0)
        image.write(CPU_TYPE_ARM64, at: 4)
        image.write(UInt32(MH_DYLIB), at: 12)
        image.write(UInt32(8), at: 16) // ncmds
        image.write(UInt32(Layout.commandsEnd - Layout.commandsOffset), at: 20) // sizeofcmds

        image.writeSegment(
            named: "__TEXT",
            at: Layout.textSegment,
            size: Layout.textSegmentSize,
            fileOffset: 0,
            fileSize: Layout.linkEditOffset,
            numberOfSections: 4
        )
        image.writeSection(
            named: "__text", at: Layout.textSection,
            fileOffset: Layout.textSectionOffset, size: 0x10, flags: 0
        )
        image.write(UInt32(Layout.relocationOffset), at: Layout.textSection + 56) // reloff
        image.write(UInt32(1), at: Layout.textSection + 60) // nreloc
        image.writeSection(
            named: "__cstring", at: Layout.cStringSection,
            fileOffset: Layout.cStringOffset, size: 6, flags: UInt32(S_CSTRING_LITERALS)
        )
        image.write("hello", at: Layout.cStringOffset)
        image.writeSection(
            named: "__ustring", at: Layout.uStringSection,
            fileOffset: Layout.uStringOffset, size: 4, flags: 0
        )
        image.write(UInt16(0x41), at: Layout.uStringOffset) // "A"
        image.writeSection(
            named: "__la_symbol_ptr", at: Layout.lazyPointerSection,
            fileOffset: Layout.lazyPointerOffset, size: 8, flags: UInt32(S_LAZY_SYMBOL_POINTERS)
        )

        image.writeSegment(
            named: "__LINKEDIT",
            at: Layout.linkEditSegment,
            size: 72,
            fileOffset: Layout.linkEditOffset,
            fileSize: Layout.linkEditSize,
            numberOfSections: 0
        )

        image.write(UInt32(LC_SYMTAB), at: Layout.symbolTable)
        image.write(UInt32(24), at: Layout.symbolTable + 4)
        image.write(UInt32(Layout.symbolOffset), at: Layout.symbolTable + 8)
        image.write(UInt32(2), at: Layout.symbolTable + 12)
        image.write(UInt32(Layout.stringTableOffset), at: Layout.symbolTable + 16)
        image.write(UInt32(Layout.stringTableSize), at: Layout.symbolTable + 20)
        for (index, stringOffset) in [UInt32(1), 8].enumerated() {
            let symbol = Layout.symbolOffset + index * 16
            image.write(stringOffset, at: symbol) // n_strx
            image.write(UInt8(0x0F), at: symbol + 4) // N_SECT | N_EXT
            image.write(UInt8(1), at: symbol + 5)
            image.write(imageBase + UInt64(Layout.textSectionOffset), at: symbol + 8)
        }
        image.write("_first", at: Layout.stringTableOffset + 1)
        image.write("_second", at: Layout.stringTableOffset + 8)
        image.write("stray", at: Layout.strayTextOffset)

        image.write(UInt32(LC_DYSYMTAB), at: Layout.dynamicSymbolTable)
        image.write(UInt32(80), at: Layout.dynamicSymbolTable + 4)
        image.write(UInt32(Layout.indirectSymbolOffset), at: Layout.dynamicSymbolTable + 56)
        image.write(UInt32(1), at: Layout.dynamicSymbolTable + 60) // nindirectsyms

        image.write(UInt32(LC_BUILD_VERSION), at: Layout.buildVersion)
        image.write(UInt32(32), at: Layout.buildVersion + 4)
        image.write(UInt32(PLATFORM_MACOS), at: Layout.buildVersion + 8)
        image.write(UInt32(1), at: Layout.buildVersion + 20) // ntools
        image.write(UInt32(TOOL_LD), at: Layout.buildTool)

        image.write(UInt32(LC_LINKER_OPTION), at: Layout.linkerOption)
        image.write(UInt32(24), at: Layout.linkerOption + 4)
        image.write(UInt32(2), at: Layout.linkerOption + 8)
        image.write("-lz\0-lc", at: Layout.linkerOption + 12)

        image.write(UInt32(LC_NOTE), at: Layout.note)
        image.write(UInt32(40), at: Layout.note + 4)
        image.write("owner", at: Layout.note + 8)
        image.write(UInt64(Layout.noteOffset), at: Layout.note + 24)
        image.write(UInt64(4), at: Layout.note + 32)
        image.write("note", at: Layout.noteOffset)

        image.write(UInt32(LC_DYLD_INFO_ONLY), at: Layout.dyldInfo)
        image.write(UInt32(48), at: Layout.dyldInfo + 4)
        image.write(UInt32(Layout.rebaseOffset), at: Layout.dyldInfo + 8)
        image.write(UInt32(2), at: Layout.dyldInfo + 12)
        image.write(UInt32(Layout.bindOffset), at: Layout.dyldInfo + 16)
        image.write(UInt32(2), at: Layout.dyldInfo + 20)
        for opcodes in [Layout.rebaseOffset, Layout.bindOffset] {
            image.write(UInt8(0x11), at: opcodes) // set type to pointer; the zero behind it ends the list
        }
        return image
    }

    /// The image with one number overwritten.
    private func open(
        damagedBy damage: (inout Image) -> Void = { _ in }
    ) throws -> MachOFile {
        var image = Self.makeImage()
        damage(&image)
        return try MachOFile(data: Data(image.bytes))
    }

    private func buildVersion(of machO: MachOFile) throws -> BuildVersionCommand {
        try XCTUnwrap(machO.loadCommands.info(of: LoadCommand.buildVersion))
    }

    private func linkerOptions(of machO: MachOFile) throws -> [String] {
        try XCTUnwrap(machO.loadCommands.info(of: LoadCommand.linkerOption)).options(in: machO)
    }

    private func noteData(of machO: MachOFile) throws -> Data {
        try XCTUnwrap(machO.loadCommands.info(of: LoadCommand.note)).data(in: machO)
    }

    /// The names a `for` loop over the symbol table meets. `map` on a
    /// collection goes through the subscript instead, which reads names on a
    /// path of its own.
    private func iteratedSymbolNames(of machO: MachOFile) throws -> [String] {
        var names: [String] = []
        for symbol in try XCTUnwrap(machO.symbols64) {
            names.append(symbol.name)
        }
        return names
    }

    private func section(_ name: String, of machO: MachOFile) throws -> Section64 {
        try XCTUnwrap(machO.sections64.first { $0.sectionName == name })
    }

    // MARK: - Intact

    /// What the damage below takes away is there to begin with.
    func testTheIntactFileReadsWhole() throws {
        let machO = try open()
        XCTAssertEqual(try iteratedSymbolNames(of: machO), ["_first", "_second"])
        XCTAssertEqual(machO.symbols.map(\.name), ["_first", "_second"])
        XCTAssertEqual(machO.sections64.map(\.sectionName), ["__text", "__cstring", "__ustring", "__la_symbol_ptr"])
        XCTAssertEqual(try buildVersion(of: machO).tools(in: machO).map(\.tool), [.ld])
        XCTAssertEqual(try linkerOptions(of: machO), ["-lz", "-lc"])
        XCTAssertEqual(try noteData(of: machO), Data("note".utf8))
        XCTAssertEqual(Array(try section("__text", of: machO).relocations(in: machO)).count, 1)
        XCTAssertEqual(machO.allCStrings, ["hello"])
        XCTAssertEqual(machO.uStrings?.map(\.string).first, "A")
        XCTAssertEqual(machO.rebaseOperations.map { Array($0).count }, 2)
        XCTAssertEqual(machO.bindOperations.map { Array($0).count }, 2)
        XCTAssertEqual(try section("__la_symbol_ptr", of: machO).numberOfIndirectSymbols, 1)
        XCTAssertEqual(machO.classicLazyBindingSymbols?.count, 1)
        XCTAssertEqual(machO.expectedMachOFileSize, Layout.fileSize)
    }

    // MARK: - Symbol names

    /// A name behind the string table is none of this file's names, even where
    /// there is text to read.
    func testANameBehindTheStringTableIsEmpty() throws {
        let machO = try open { image in
            image.write(UInt32(Layout.stringTableSize), at: Layout.symbolOffset)
        }
        XCTAssertEqual(try iteratedSymbolNames(of: machO), ["", "_second"])
        XCTAssertEqual(machO.symbols.map(\.name), ["", "_second"])
    }

    /// The largest offset leads four gigabytes on, outside any mapping.
    func testANameFarOutsideTheFileIsEmpty() throws {
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.symbolOffset)
        }
        XCTAssertEqual(try iteratedSymbolNames(of: machO), ["", "_second"])
        XCTAssertEqual(machO.symbols.map(\.name), ["", "_second"])
    }

    /// The last name of a table without a closing zero ends with the table.
    func testANameWithoutATerminatorEndsWithTheStringTable() throws {
        let machO = try open { image in
            image.write("X", at: Layout.stringTableOffset + Layout.stringTableSize - 1)
        }
        XCTAssertEqual(try iteratedSymbolNames(of: machO), ["_first", "_secondX"])
        XCTAssertEqual(machO.symbols.map(\.name), ["_first", "_secondX"])
    }

    // MARK: - Counts in load commands

    func testMoreSectionsThanTheirCommandHoldsReadsThoseItHolds() throws {
        for numberOfSections in [UInt32(5), 0xFFFF, .max] {
            let machO = try open { image in
                image.write(numberOfSections, at: Layout.textSegment + 64)
            }
            XCTAssertEqual(
                machO.sections64.map(\.sectionName),
                ["__text", "__cstring", "__ustring", "__la_symbol_ptr"],
                "\(numberOfSections)"
            )
        }
    }

    func testMoreBuildToolsThanTheirCommandHoldsReadsThoseItHolds() throws {
        for numberOfTools in [UInt32(2), 0xFFFF, .max] {
            let machO = try open { image in
                image.write(numberOfTools, at: Layout.buildVersion + 20)
            }
            XCTAssertEqual(try buildVersion(of: machO).tools(in: machO).map(\.tool), [.ld], "\(numberOfTools)")
        }
    }

    func testAnUnknownBuildToolIsNil() throws {
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.buildTool)
        }
        XCTAssertEqual(try buildVersion(of: machO).tools(in: machO).map(\.tool), [nil])
    }

    func testMoreLinkerOptionsThanTheirCommandHoldsReadsThoseItHolds() throws {
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.linkerOption + 8)
        }
        XCTAssertEqual(try linkerOptions(of: machO).prefix(2), ["-lz", "-lc"])
    }

    // MARK: - Offsets and sizes outside the file

    func testANoteOutsideTheFileIsEmpty() throws {
        for size in [UInt64(Layout.fileSize), .max] {
            let machO = try open { image in
                image.write(size, at: Layout.note + 32)
            }
            XCTAssertEqual(try noteData(of: machO), Data(), "\(size)")
        }
        let machO = try open { image in
            image.write(UInt64.max, at: Layout.note + 24)
        }
        XCTAssertEqual(try noteData(of: machO), Data())
    }

    func testRelocationsOutsideTheFileAreEmpty() throws {
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.textSection + 60)
        }
        XCTAssertEqual(Array(try section("__text", of: machO).relocations(in: machO)).count, 0)
    }

    func testStringsOutsideTheFileAreEmpty() throws {
        for size in [UInt64(Layout.fileSize), .max] {
            let machO = try open { image in
                image.write(size, at: Layout.cStringSection + 40)
                image.write(size, at: Layout.uStringSection + 40)
            }
            XCTAssertEqual(machO.allCStrings, [], "\(size)")
            XCTAssertEqual(machO.uStrings.map { Array($0).count } ?? 0, 0, "\(size)")
        }
    }

    func testOpcodesOutsideTheFileAreEmpty() throws {
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.dyldInfo + 12)
            image.write(UInt32.max, at: Layout.dyldInfo + 20)
        }
        XCTAssertEqual(machO.rebaseOperations.map { Array($0).count }, 0)
        XCTAssertEqual(machO.bindOperations.map { Array($0).count }, 0)
    }

    func testMoreIndirectSymbolsThanTheTableHoldsReadsThoseItHolds() throws {
        for size in [UInt64(0x100), .max] {
            let machO = try open { image in
                image.write(size, at: Layout.lazyPointerSection + 40)
            }
            XCTAssertEqual(machO.classicLazyBindingSymbols?.count, 1, "\(size)")
        }
        let machO = try open { image in
            image.write(UInt32.max, at: Layout.lazyPointerSection + 68) // reserved1
        }
        XCTAssertEqual(machO.classicLazyBindingSymbols?.count, 0)
    }

    /// `__TEXT` is only consulted to tell whether the link-edit data lies in
    /// another file of a dyld cache.
    func testAFileOffsetAboveIntMaxDoesNotStopTheSymbols() throws {
        let machO = try open { image in
            image.write(UInt64.max, at: Layout.textSegment + 40)
        }
        XCTAssertEqual(machO.symbols.map(\.name), ["_first", "_second"])
        XCTAssertNil(machO.expectedMachOFileSize)
    }

    func testAnAddressPastTheLastFileOffsetHasNone() throws {
        let machO = try open { image in
            image.write(UInt64.max, at: Layout.textSegment + 40)
        }
        XCTAssertNil(machO.fileOffset(of: Self.imageBase + 0x10))
        XCTAssertEqual(
            machO.fileOffset(of: Self.imageBase + UInt64(Layout.linkEditOffset)),
            UInt64(Layout.linkEditOffset)
        )
    }
}
