import XCTest
@testable import MachOKit

final class LazyLoadDylibTests: XCTestCase {
    // DYLD_CHAINED_PTR_64_OFFSET uses a four-byte stride for its next field.
    private let nextPointer = UInt64(2) << 51
    private let bind = UInt64(1) << 63

    func testMixedChainPreservesRebasesAndBinds() throws {
        try withFixups(words: [nextPointer | 0x1234, bind | nextPointer, 0x5678]) { pointers, reader in
            XCTAssertNotNil(pointers, reader)
            guard let pointers else { return }
            XCTAssertEqual(pointers.map(\.offset), [0x1000, 0x1008, 0x1010], reader)
            XCTAssertEqual(pointers.compactMap { $0.fixupInfo.bind?.ordinal }, [0], reader)
            XCTAssertEqual(pointers.compactMap { $0.fixupInfo.rebase?.target }, [0x1234, 0x5678], reader)
        }
    }

    func testBindOnlyChainRemainsReadable() throws {
        try withFixups(words: [bind | nextPointer, bind | 1], symbolsCount: 2) { pointers, reader in
            XCTAssertNotNil(pointers, reader)
            guard let pointers else { return }
            XCTAssertEqual(pointers.map(\.offset), [0x1000, 0x1008], reader)
            XCTAssertEqual(pointers.compactMap { $0.fixupInfo.bind?.ordinal }, [0, 1], reader)
        }
    }

    func testMixedChainRejectsInvalidBindOrdinal() throws {
        try withFixups(words: [nextPointer | 0x1234, bind | 1]) { pointers, reader in
            XCTAssertNil(pointers, reader)
        }
    }

    func testUnterminatedChainRemainsUnavailable() throws {
        try withFixups(words: [bind | nextPointer], chainOffset: 0x2FF8) { pointers, reader in
            XCTAssertNil(pointers, reader)
        }
    }

    /// A file can hold thousands of these commands, with `__LINKEDIT` behind
    /// them. Looking that segment up again for each one took 4,000 walks over
    /// 4,000 commands.
    func testManyCommandsAreReadInOneWalk() throws {
        let commandCount = 4000
        let secondsAllowed = 2.0
        let data = makeFixture(commandCount: commandCount)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MachOKit-LazyLoad-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try MachOFile(url: url)
        let fileStart = ProcessInfo.processInfo.systemUptime
        let fileDylibs = file.lazyLoadDylibs
        let filePaths = Set(fileDylibs.map { $0.loadPath(in: file) })
        let fileSeconds = ProcessInfo.processInfo.systemUptime - fileStart
        XCTAssertEqual(fileDylibs.count, commandCount)
        XCTAssertEqual(filePaths, ["/a"])
        XCTAssertLessThan(fileSeconds, secondsAllowed, "MachOFile")

        try data.withUnsafeBytes { bytes in
            let start = try XCTUnwrap(bytes.baseAddress)
            let image = MachOImage(ptr: start.assumingMemoryBound(to: mach_header.self))
            let imageStart = ProcessInfo.processInfo.systemUptime
            let imageDylibs = image.lazyLoadDylibs
            let imageSeconds = ProcessInfo.processInfo.systemUptime - imageStart
            XCTAssertEqual(imageDylibs.count, commandCount)
            XCTAssertEqual(imageDylibs.first?.loadPath(in: image), "/a")
            XCTAssertLessThan(imageSeconds, secondsAllowed, "MachOImage")
        }
    }

    /// The string of a payload is as long as the file says, and any number of
    /// commands and symbols can name it: a reader that wants its first bytes
    /// must not pay for all of it every time.
    func testReadingTheStartOfALongStringDoesNotScanAllOfIt() throws {
        let readCount = 8000
        let secondsAllowed = 2.0
        let start = "/" + String(repeating: "a", count: 1023)
        let validString = Data(repeating: UInt8(ascii: "a"), count: 8 << 20)
        for lastByte in [UInt8(ascii: "a"), 0xFF] {
            let strings = Data("/".utf8) + validString + [lastByte, 0]
            try withLazyDylib(strings: strings) { read, reader in
                let startTime = ProcessInfo.processInfo.systemUptime
                for _ in 0 ..< readCount {
                    for string in read(1024) where string?.string != start || string?.isTruncated != true {
                        return XCTFail("\(reader) read \(String(describing: string?.string.utf8.count)) bytes")
                    }
                    guard ProcessInfo.processInfo.systemUptime - startTime < secondsAllowed else {
                        return XCTFail("\(reader) took over \(secondsAllowed) s, last byte \(lastByte)")
                    }
                }
            }
        }
    }

    func testAStringIsCutAtTheMaximumLengthOnly() throws {
        try withLazyDylib(strings: Data("/abc\0".utf8)) { read, reader in
            for (maximumLength, expected, isTruncated) in [
                (0, "", true), (3, "/ab", true), (4, "/abc", false), (5, "/abc", false), (.max, "/abc", false), (-1, "", true),
            ] {
                for string in read(maximumLength) {
                    XCTAssertEqual(string?.string, expected, "\(reader), \(maximumLength)")
                    XCTAssertEqual(string?.isTruncated, isTruncated, "\(reader), \(maximumLength)")
                }
            }
        }
    }

    /// "\u{20AC}" takes three bytes and "\u{1F600}" four.
    func testAStringIsCutBetweenCharacters() throws {
        try withLazyDylib(strings: Data("/\u{20AC}\u{1F600}\0".utf8)) { read, reader in
            for (maximumLength, expected) in [
                (1, "/"), (2, "/"), (3, "/"), (4, "/\u{20AC}"), (7, "/\u{20AC}"), (8, "/\u{20AC}\u{1F600}"),
            ] {
                for string in read(maximumLength) {
                    XCTAssertEqual(string?.string, expected, "\(reader), \(maximumLength)")
                    XCTAssertEqual(string?.isTruncated, maximumLength < 8, "\(reader), \(maximumLength)")
                }
            }
        }
    }

    func testAnInvalidStringIsNotReadAtItsStart() throws {
        // Not UTF-8 at the third byte, then no terminator within the payload,
        // then nothing but the inner bytes of characters.
        for strings in [Data([0x2F, 0x61, 0xFF, 0x61, 0]), Data("/abc".utf8), Data(repeating: 0x80, count: 6) + [0]] {
            try withLazyDylib(strings: strings) { read, reader in
                for string in read(4) {
                    XCTAssertNil(string, reader)
                }
            }
        }
        // What lies behind the maximum length is not looked at.
        for strings in [Data([0x2F, 0x61, 0xFF, 0x61, 0]), Data("/abc".utf8)] {
            try withLazyDylib(strings: strings) { read, reader in
                for string in read(2) {
                    XCTAssertEqual(string?.string, "/a", reader)
                    XCTAssertEqual(string?.isTruncated, true, reader)
                }
            }
        }
    }

    /// Hands over, for a file and for an image whose payload holds `strings`
    /// behind its header, what reads the first of them with a maximum length:
    /// as the load path, and as a symbol name.
    private func withLazyDylib(
        strings: Data,
        check: (_ read: (Int) -> [LazyLoadDylib.BoundedString?], _ reader: String) throws -> Void
    ) throws {
        let data = makeFixture(commandCount: 1, strings: strings)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MachOKit-LazyLoad-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let stringOffset = LazyLoadDylib.layoutSize
        let file = try MachOFile(url: url)
        let fileDylib = try XCTUnwrap(file.lazyLoadDylibs.first)
        try check({ maximumLength in
            [
                fileDylib.loadPath(in: file, maximumLength: maximumLength),
                fileDylib.symbolName(at: stringOffset, in: file, maximumLength: maximumLength),
            ]
        }, "MachOFile")

        try data.withUnsafeBytes { bytes in
            let start = try XCTUnwrap(bytes.baseAddress)
            let image = MachOImage(ptr: start.assumingMemoryBound(to: mach_header.self))
            let imageDylib = try XCTUnwrap(image.lazyLoadDylibs.first)
            try check({ maximumLength in
                [
                    imageDylib.loadPath(in: image, maximumLength: maximumLength),
                    imageDylib.symbolName(at: stringOffset, in: image, maximumLength: maximumLength),
                ]
            }, "MachOImage")
        }
    }

    /// `__TEXT`, `commandCount` lazy load commands that share one payload,
    /// then `__LINKEDIT`. File and VM offsets match.
    ///
    /// - Parameter strings: What the payload holds behind its header, up to
    ///   its end; "/a" and zeros if `nil`.
    private func makeFixture(commandCount: Int, strings: Data? = nil) -> Data {
        let preferredLoadAddress: UInt64 = 0x1_0000_0000
        let linkeditOffset = 0x20000
        let payloadSize = strings.map { LazyLoadDylib.layoutSize + $0.count } ?? 0x100
        let linkeditSize = max(0x1000, payloadSize)

        func bytes<Value>(of value: Value) -> Data {
            withUnsafeBytes(of: value) { Data($0) }
        }
        func segment(_ name: String, offset: Int, size: Int) -> Data {
            var segment = segment_command_64()
            segment.cmd = UInt32(LC_SEGMENT_64)
            segment.cmdsize = UInt32(MemoryLayout<segment_command_64>.size)
            withUnsafeMutableBytes(of: &segment.segname) { $0.copyBytes(from: name.utf8) }
            segment.vmaddr = preferredLoadAddress + UInt64(offset)
            segment.vmsize = UInt64(size)
            segment.fileoff = UInt64(offset)
            segment.filesize = UInt64(size)
            return bytes(of: segment)
        }

        var lazyCommand = linkedit_data_command()
        lazyCommand.cmd = UInt32(LC_LAZY_LOAD_DYLIB_INFO)
        lazyCommand.cmdsize = UInt32(MemoryLayout<linkedit_data_command>.size)
        lazyCommand.dataoff = UInt32(linkeditOffset)
        lazyCommand.datasize = UInt32(payloadSize)
        let lazyCommandBytes = bytes(of: lazyCommand)

        var commands = segment("__TEXT", offset: 0, size: linkeditOffset)
        for _ in 0 ..< commandCount {
            commands.append(lazyCommandBytes)
        }
        commands.append(segment("__LINKEDIT", offset: linkeditOffset, size: linkeditSize))

        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.filetype = UInt32(MH_DYLIB)
        header.ncmds = UInt32(commandCount + 2)
        header.sizeofcmds = UInt32(commands.count)

        var payload = LazyLoadDylib.Layout()
        payload.loadPathOffset = UInt32(MemoryLayout<LazyLoadDylib.Layout>.size)

        var data = bytes(of: header) + commands
        precondition(data.count <= linkeditOffset)
        data.append(Data(count: linkeditOffset - data.count))
        data.append(bytes(of: payload) + (strings ?? Data("/a\0".utf8)))
        data.append(Data(count: linkeditOffset + linkeditSize - data.count))
        return data
    }

    private func withFixups(
        words: [UInt64],
        symbolsCount: UInt32 = 1,
        chainOffset: Int = 0x1000,
        check: ([DyldChainedFixupPointer]?, String) -> Void
    ) throws {
        let data = makeFixture(words: words, symbolsCount: symbolsCount, chainOffset: chainOffset)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MachOKit-LazyLoad-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try MachOFile(url: url)
        XCTAssertEqual(file.lazyLoadDylibs.count, 1)
        let fileDylib = try XCTUnwrap(file.lazyLoadDylibs.first)
        check(fileDylib.fixups(in: file), "MachOFile")

        try data.withUnsafeBytes { bytes in
            let image = MachOImage(ptr: bytes.baseAddress!.assumingMemoryBound(to: mach_header.self))
            XCTAssertEqual(image.lazyLoadDylibs.count, 1)
            let imageDylib = try XCTUnwrap(image.lazyLoadDylibs.first)
            check(imageDylib.fixups(in: image), "MachOImage")
        }
    }

    private func makeFixture(words: [UInt64], symbolsCount: UInt32, chainOffset: Int) -> Data {
        // Matching file and VM offsets let the same fixture exercise both readers.
        let preferredLoadAddress: UInt64 = 0x1_0000_0000
        let linkeditOffset = 0x2000
        var data = Data(count: 0x3000)

        func store<Value>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value) { bytes in
                data.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
            }
        }

        var header = mach_header_64()
        header.magic = UInt32(MH_MAGIC_64)
        header.cputype = CPU_TYPE_ARM64
        header.filetype = UInt32(MH_DYLIB)
        header.ncmds = 4
        header.sizeofcmds = UInt32(3 * MemoryLayout<segment_command_64>.size + MemoryLayout<linkedit_data_command>.size)
        store(header, at: 0)

        var commandOffset = MemoryLayout<mach_header_64>.size
        for (index, name) in ["__TEXT", "__DATA", "__LINKEDIT"].enumerated() {
            var segment = segment_command_64()
            segment.cmd = UInt32(LC_SEGMENT_64)
            segment.cmdsize = UInt32(MemoryLayout<segment_command_64>.size)
            withUnsafeMutableBytes(of: &segment.segname) { bytes in
                bytes.copyBytes(from: name.utf8)
            }
            segment.vmaddr = preferredLoadAddress + UInt64(index * 0x1000)
            segment.vmsize = 0x1000
            segment.fileoff = UInt64(index * 0x1000)
            segment.filesize = 0x1000
            segment.maxprot = VM_PROT_READ | VM_PROT_WRITE
            segment.initprot = VM_PROT_READ | VM_PROT_WRITE
            store(segment, at: commandOffset)
            commandOffset += MemoryLayout<segment_command_64>.size
        }

        var command = linkedit_data_command()
        command.cmd = UInt32(LC_LAZY_LOAD_DYLIB_INFO)
        command.cmdsize = UInt32(MemoryLayout<linkedit_data_command>.size)
        command.dataoff = UInt32(linkeditOffset)
        command.datasize = 0x100
        store(command, at: commandOffset)

        var lazy = LazyLoadDylib.Layout()
        lazy.loadPathOffset = UInt32(MemoryLayout<LazyLoadDylib.Layout>.size)
        lazy.flagImageOffset = 0x1100
        lazy.pointerFormat = UInt16(DYLD_CHAINED_PTR_64_OFFSET)
        lazy.chainStartImageOffset = UInt32(chainOffset)
        lazy.symbolsCount = symbolsCount
        lazy.symbolStringArrayOffset = 0x40
        store(lazy, at: linkeditOffset)

        for (offset, string) in [
            (Int(lazy.loadPathOffset), "/usr/lib/libLazyFixture.dylib\0"),
            (0x50, "_first\0"),
            (0x60, "_second\0"),
        ] {
            let start = linkeditOffset + offset
            data.replaceSubrange(start ..< start + string.utf8.count, with: string.utf8)
        }
        store(UInt32(0x50), at: linkeditOffset + 0x40)
        store(UInt32(0x60), at: linkeditOffset + 0x44)

        for (index, word) in words.enumerated() {
            store(word, at: chainOffset + index * MemoryLayout<UInt64>.size)
        }
        return data
    }
}

// Stands in for the reads with a maximum length until MachOKit has them: reads
// the whole string and cuts it, as a caller has to today.
extension LazyLoadDylib {
    struct BoundedString {
        let string: String
        let isTruncated: Bool

        init?(_ string: String?, maximumLength: Int) {
            guard let string else { return nil }
            isTruncated = string.utf8.count > maximumLength
            self.string = isTruncated
                ? String(string[..<string.utf8.index(string.startIndex, offsetBy: max(maximumLength, 0))])
                : string
        }
    }

    func loadPath(in machO: MachOFile, maximumLength: Int) -> BoundedString? {
        .init(loadPath(in: machO), maximumLength: maximumLength)
    }

    func loadPath(in machO: MachOImage, maximumLength: Int) -> BoundedString? {
        .init(loadPath(in: machO), maximumLength: maximumLength)
    }

    func symbolName(at offset: Int, in machO: MachOFile, maximumLength: Int) -> BoundedString? {
        .init(symbolName(at: offset, in: machO), maximumLength: maximumLength)
    }

    func symbolName(at offset: Int, in machO: MachOImage, maximumLength: Int) -> BoundedString? {
        .init(symbolName(at: offset, in: machO), maximumLength: maximumLength)
    }
}
