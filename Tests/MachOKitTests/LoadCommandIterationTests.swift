import XCTest
@testable import MachOKit

/// Walking a load command list that holds something MachOKit does not know,
/// or that is damaged. A command with an unknown `cmd` still states its size,
/// so the commands behind it stay reachable: ending the walk there would lose
/// the symbol table, the dependencies and the code signature without a word.
/// A size below that of `load_command` itself, on the other hand, leaves no
/// way to find the next command.
///
/// The lists are synthetic: an `LC_UUID`, the command under test, and an
/// `LC_SOURCE_VERSION`.
final class LoadCommandIterationTests: XCTestCase {
    private static let uuidCommandSize = 24
    private static let sourceVersionCommandSize = 16
    /// Not assigned to any `LC_*` constant, in either byte order.
    private static let unknownCommand: UInt32 = 0x7F

    private enum ByteOrder: CaseIterable {
        case little
        case big

        var isSwapped: Bool {
            switch self {
            case .little: UInt32(1).littleEndian != 1
            case .big: UInt32(1).bigEndian != 1
            }
        }

        static var native: Self { Self.little.isSwapped ? .big : .little }
    }

    /// A command of `byteCount` zeroed bytes behind its `cmd` and `cmdsize`.
    /// `declaredSize` is what `cmdsize` says when that is not `byteCount`.
    private static func commandBytes(
        _ command: UInt32,
        byteCount: Int,
        declaredSize: UInt32? = nil,
        byteOrder: ByteOrder
    ) -> [UInt8] {
        let fields = [command, declaredSize ?? UInt32(byteCount)].flatMap { field in
            withUnsafeBytes(of: byteOrder == .little ? field.littleEndian : field.bigEndian, Array.init)
        }
        return fields + [UInt8](repeating: 0, count: byteCount - fields.count)
    }

    private static func uuidCommandBytes(byteOrder: ByteOrder) -> [UInt8] {
        commandBytes(UInt32(LC_UUID), byteCount: uuidCommandSize, byteOrder: byteOrder)
    }

    private static func sourceVersionCommandBytes(byteOrder: ByteOrder) -> [UInt8] {
        commandBytes(UInt32(LC_SOURCE_VERSION), byteCount: sourceVersionCommandSize, byteOrder: byteOrder)
    }

    private func commandsInFile(
        _ bytes: [UInt8],
        numberOfCommands: Int,
        byteOrder: ByteOrder
    ) -> [LoadCommand] {
        Array(
            MachOFile.LoadCommands(
                data: Data(bytes),
                numberOfCommands: numberOfCommands,
                isSwapped: byteOrder.isSwapped
            )
        )
    }

    private func commandsInImage(_ bytes: [UInt8], numberOfCommands: Int) throws -> [LoadCommand] {
        try bytes.withUnsafeBytes { buffer in
            let start = try XCTUnwrap(buffer.baseAddress)
            return Array(MachOImage.LoadCommands(start: start, numberOfCommands: numberOfCommands))
        }
    }

    // MARK: - Unknown commands

    private static func listWithAnUnknownCommand(byteOrder: ByteOrder) -> [UInt8] {
        uuidCommandBytes(byteOrder: byteOrder)
            + commandBytes(unknownCommand, byteCount: 32, byteOrder: byteOrder)
            + sourceVersionCommandBytes(byteOrder: byteOrder)
    }

    private func assertOnlyTheUnknownCommandIsMissing(
        _ commands: [LoadCommand],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(commands.map(\.type), [.uuid, .sourceVersion], message, file: file, line: line)
        guard case let .sourceVersion(command) = commands.last else { return }
        XCTAssertEqual(command.offset, 56, message, file: file, line: line)
        XCTAssertEqual(command.layout.cmdsize, 16, message, file: file, line: line)
    }

    func testAnUnknownLoadCommandDoesNotEndTheWalkOfAFile() {
        for byteOrder in ByteOrder.allCases {
            let commands = commandsInFile(
                Self.listWithAnUnknownCommand(byteOrder: byteOrder),
                numberOfCommands: 3,
                byteOrder: byteOrder
            )
            assertOnlyTheUnknownCommandIsMissing(commands, "\(byteOrder)")
        }
    }

    func testAnUnknownLoadCommandDoesNotEndTheWalkOfAnImage() throws {
        let commands = try commandsInImage(
            Self.listWithAnUnknownCommand(byteOrder: .native),
            numberOfCommands: 3
        )
        assertOnlyTheUnknownCommandIsMissing(commands)
    }

    /// An unknown command is one of the `ncmds` the header counts, so skipping
    /// it must not let the walk run on into the bytes behind the list.
    func testAnUnknownLoadCommandCountsTowardsTheNumberOfCommands() throws {
        let bytes = Self.listWithAnUnknownCommand(byteOrder: .native)
        XCTAssertEqual(
            commandsInFile(bytes, numberOfCommands: 2, byteOrder: .native).map(\.type),
            [.uuid]
        )
        XCTAssertEqual(try commandsInImage(bytes, numberOfCommands: 2).map(\.type), [.uuid])
    }

    // MARK: - Commands smaller than their header

    /// A known command, so that only its size can end the walk.
    private static func listWithACommand(declaringSize declaredSize: UInt32, byteOrder: ByteOrder) -> [UInt8] {
        uuidCommandBytes(byteOrder: byteOrder)
            + commandBytes(
                UInt32(LC_UUID),
                byteCount: uuidCommandSize,
                declaredSize: declaredSize,
                byteOrder: byteOrder
            )
            + sourceVersionCommandBytes(byteOrder: byteOrder)
    }

    func testACommandSmallerThanItsHeaderEndsTheWalkOfAFile() {
        for byteOrder in ByteOrder.allCases {
            for declaredSize: UInt32 in [0, 4, 7] {
                let commands = commandsInFile(
                    Self.listWithACommand(declaringSize: declaredSize, byteOrder: byteOrder),
                    numberOfCommands: 3,
                    byteOrder: byteOrder
                )
                XCTAssertEqual(commands.map(\.type), [.uuid], "\(byteOrder), cmdsize \(declaredSize)")
            }
        }
    }

    func testACommandSmallerThanItsHeaderEndsTheWalkOfAnImage() throws {
        for declaredSize: UInt32 in [0, 4, 7] {
            let commands = try commandsInImage(
                Self.listWithACommand(declaringSize: declaredSize, byteOrder: .native),
                numberOfCommands: 3
            )
            XCTAssertEqual(commands.map(\.type), [.uuid], "cmdsize \(declaredSize)")
        }
    }

    // MARK: - The end of the data

    /// The data is a slice of a longer buffer that goes on with a complete
    /// command, so a read past the slice finds one instead of random memory.
    func testTheWalkOfAFileStaysInsideItsData() {
        let bytes = Self.uuidCommandBytes(byteOrder: .native)
            + Self.uuidCommandBytes(byteOrder: .native)
        let byteCountsWithoutASecondCommand = [
            Self.uuidCommandSize + 4, // half of the next command's header
            Self.uuidCommandSize + 8, // its header, but not the rest of it
        ]
        for byteCount in byteCountsWithoutASecondCommand {
            let commands = MachOFile.LoadCommands(
                data: Data(bytes)[0 ..< byteCount],
                numberOfCommands: 2,
                isSwapped: false
            )
            XCTAssertEqual(commands.map(\.type), [.uuid], "\(byteCount) bytes")
        }
    }

    /// An image is not bounded by a buffer, only by the `sizeofcmds` of its
    /// header. The bytes behind the commands hold a complete one, so a walk
    /// that leaves them finds it instead of random memory.
    private func commandsInImage(
        _ commandBytes: [UInt8],
        numberOfCommands: UInt32,
        sizeOfCommands: Int
    ) throws -> [LoadCommand] {
        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.filetype = UInt32(MH_DYLIB)
        header.ncmds = numberOfCommands
        header.sizeofcmds = UInt32(sizeOfCommands)
        let imageBytes = withUnsafeBytes(of: header, Array.init) + commandBytes
        return try imageBytes.withUnsafeBytes { buffer in
            let start = try XCTUnwrap(buffer.baseAddress)
            return Array(MachOImage(ptr: start.assumingMemoryBound(to: mach_header.self)).loadCommands)
        }
    }

    func testTheWalkOfAnImageStaysInsideTheSizeOfItsCommands() throws {
        let bytes = Self.uuidCommandBytes(byteOrder: .native)
            + Self.uuidCommandBytes(byteOrder: .native)
        for sizeOfCommands in [Self.uuidCommandSize, Self.uuidCommandSize + 4, Self.uuidCommandSize + 8] {
            let commands = try commandsInImage(bytes, numberOfCommands: 2, sizeOfCommands: sizeOfCommands)
            XCTAssertEqual(commands.map(\.type), [.uuid], "sizeofcmds \(sizeOfCommands)")
        }
        let commands = try commandsInImage(bytes, numberOfCommands: 2, sizeOfCommands: bytes.count)
        XCTAssertEqual(commands.map(\.type), [.uuid, .uuid])
    }

    /// Skipping an unknown command follows its `cmdsize`, which can lead out
    /// of the commands.
    func testAnUnknownCommandCannotLeadTheWalkOfAnImageOutOfItsCommands() throws {
        let unknownCommandSize = 32
        let bytes = Self.uuidCommandBytes(byteOrder: .native)
            + Self.commandBytes(Self.unknownCommand, byteCount: unknownCommandSize, byteOrder: .native)
            + Self.sourceVersionCommandBytes(byteOrder: .native)
        let commands = try commandsInImage(
            bytes,
            numberOfCommands: 3,
            sizeOfCommands: Self.uuidCommandSize + unknownCommandSize - 8
        )
        XCTAssertEqual(commands.map(\.type), [.uuid])
    }

    // MARK: - Walks for one type

    /// `segments`, `text64`, `symtab` and their like walk the raw headers
    /// instead of decoding every command. That walk has to reach the same
    /// commands, or a list with an unknown one would still lose its symbols.
    func testTheWalkForOneTypeReachesWhatTheDecodingWalkDoes() throws {
        for byteOrder in ByteOrder.allCases {
            let lists = [Self.listWithAnUnknownCommand(byteOrder: byteOrder)]
                + [0, 4, 7, 4096].map { Self.listWithACommand(declaringSize: $0, byteOrder: byteOrder) }
            for (index, bytes) in lists.enumerated() {
                for numberOfCommands in 0 ... 3 {
                    let message = "\(byteOrder), list \(index), \(numberOfCommands) commands"
                    let commands = MachOFile.LoadCommands(
                        data: Data(bytes),
                        numberOfCommands: numberOfCommands,
                        isSwapped: byteOrder.isSwapped
                    )
                    XCTAssertEqual(
                        commands._uncheckedInfos(.uuid, as: UUIDCommand.self).map(\.offset),
                        commands.infos(of: LoadCommand.uuid).map(\.offset),
                        message
                    )
                    XCTAssertEqual(
                        commands._uncheckedInfos(.sourceVersion, as: SourceVersionCommand.self).map(\.offset),
                        commands.infos(of: LoadCommand.sourceVersion).map(\.offset),
                        message
                    )
                }
            }
        }
    }

    func testTheWalkOfAnImageForOneTypeReachesWhatTheDecodingWalkDoes() throws {
        let bytes = Self.listWithAnUnknownCommand(byteOrder: .native)
        try bytes.withUnsafeBytes { buffer in
            let start = try XCTUnwrap(buffer.baseAddress)
            for sizeOfCommands in 0 ... bytes.count {
                let commands = MachOImage.LoadCommands(
                    start: start,
                    numberOfCommands: 3,
                    sizeOfCommands: sizeOfCommands
                )
                XCTAssertEqual(
                    commands._uncheckedInfos(.sourceVersion, as: SourceVersionCommand.self).map(\.offset),
                    commands.infos(of: LoadCommand.sourceVersion).map(\.offset),
                    "sizeofcmds \(sizeOfCommands)"
                )
            }
            let commands = MachOImage.LoadCommands(start: start, numberOfCommands: 3, sizeOfCommands: bytes.count)
            XCTAssertEqual(commands._uncheckedInfos(.sourceVersion, as: SourceVersionCommand.self).map(\.offset), [56])
        }
    }
}
