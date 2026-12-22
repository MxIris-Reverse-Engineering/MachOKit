import XCTest
@testable import MachOKit

/// Which `LC_LOAD_DYLIB` commands are a `dylib_use_command`. Its marker takes
/// the place of a `dylib_command`'s timestamp, and its flags follow at +24,
/// right in front of the path. As in dyld, the marker alone does not make one:
/// the path has to start at +28, or the bytes at the flags' place are the
/// path's.
///
/// https://github.com/apple-oss-distributions/dyld/blob/main/mach_o/Header.cpp
/// (`Header::loadCommandToDylibKind`)
final class DylibUseCommandTests: XCTestCase {
    private static let marker: UInt32 = 0x1A74_1800
    private static let path = "/usr/lib/libFixture.dylib"

    func testAMarkedCommandWithThePathBehindItsFlagsIsADylibUseCommand() throws {
        try withReaders(nameOffset: 28, timestamp: Self.marker, flags: DYLIB_USE_UPWARD) { command, useCommand, dependency, reader in
            XCTAssertTrue(command.isDylibUseCommand, reader)
            XCTAssertEqual(useCommand?.flags, .upward, reader)
            XCTAssertEqual(dependency.useFlags, .upward, reader)
            XCTAssertEqual(dependency.dylib.name, Self.path, reader)
        }
    }

    /// The path starts at +24, where the flags would be: `/usr` is
    /// 0x7273752F, whose low bits would read as every flag there is.
    func testAMarkedCommandWhoseFlagsWouldBeItsPathHasNone() throws {
        try withReaders(nameOffset: 24, timestamp: Self.marker) { command, useCommand, dependency, reader in
            XCTAssertFalse(command.isDylibUseCommand, reader)
            XCTAssertNil(useCommand, reader)
            XCTAssertEqual(dependency.useFlags, [], reader)
            XCTAssertEqual(dependency.dylib.name, Self.path, reader)
        }
    }

    /// 24 bytes hold a `dylib_command` without its path. The word behind them
    /// belongs to the next command.
    func testAMarkedCommandTooSmallForTheFlagsHasNone() throws {
        try withReaders(
            nameOffset: 28,
            timestamp: Self.marker,
            flags: DYLIB_USE_UPWARD,
            declaredSize: 24
        ) { command, useCommand, dependency, reader in
            XCTAssertFalse(command.isDylibUseCommand, reader)
            XCTAssertNil(useCommand, reader)
            XCTAssertEqual(dependency.useFlags, [], reader)
        }
    }

    func testAnUnmarkedCommandIsAPlainDylibCommand() throws {
        try withReaders(nameOffset: 28, timestamp: 2, flags: DYLIB_USE_UPWARD) { command, useCommand, dependency, reader in
            XCTAssertFalse(command.isDylibUseCommand, reader)
            XCTAssertNil(useCommand, reader)
            XCTAssertEqual(dependency.useFlags, [], reader)
        }
    }

    /// Reads one `LC_LOAD_DYLIB` from a file and from memory. Without `flags`
    /// the path follows the six words of a `dylib_command`.
    private func withReaders(
        nameOffset: UInt32,
        timestamp: UInt32,
        flags: Int32? = nil,
        declaredSize: UInt32? = nil,
        check: (DylibCommand, DylibUseCommand?, DependedDylib, String) throws -> Void
    ) throws {
        var command = [UInt32(LC_LOAD_DYLIB), 0, nameOffset, timestamp, 0x1_0000, 0x1_0000]
        if let flags { command.append(UInt32(flags)) }
        let pathBytes = Data((Self.path + "\0").utf8)
        let commandSize = (command.count * 4 + pathBytes.count + 7) / 8 * 8
        command[1] = declaredSize ?? UInt32(commandSize)

        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.filetype = UInt32(MH_DYLIB)
        header.ncmds = 1
        header.sizeofcmds = UInt32(commandSize)

        var data = withUnsafeBytes(of: header) { Data($0) }
        data.append(command.withUnsafeBytes { Data($0) })
        data.append(pathBytes)
        data.append(Data(count: 256))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MachOKit-DylibUse-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try MachOFile(url: url)
        let fileCommand = try XCTUnwrap(file.loadCommands.info(of: LoadCommand.loadDylib))
        try check(
            fileCommand,
            fileCommand.dylibUseCommand(in: file),
            try XCTUnwrap(file.dependencies.first),
            "MachOFile"
        )

        try data.withUnsafeBytes { bytes in
            let start = try XCTUnwrap(bytes.baseAddress)
            let image = MachOImage(ptr: start.assumingMemoryBound(to: mach_header.self))
            let imageCommand = try XCTUnwrap(image.loadCommands.info(of: LoadCommand.loadDylib))
            try check(
                imageCommand,
                imageCommand.dylibUseCommand(in: image),
                try XCTUnwrap(image.dependencies.first),
                "MachOImage"
            )
        }
    }
}
