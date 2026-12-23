//
//  TruncatedFileOpeningTests.swift
//  MachOKit
//

import XCTest
@testable import MachOKit
import MachOKitC

/// A file cut off by an interrupted copy or download must fail to open, not
/// stop the process.
///
/// Every initializer here is `throws`, but read the header and the tables it
/// leads to with `try!`: a dyld cache shorter than its header, or cut before
/// its mapping table, trapped while it was being opened. One cut later opened,
/// and trapped at the first read past its end — or, as a sub-cache in the
/// middle of a full cache, read the bytes of the file mapped after it.
///
/// Before the fix most of these tests stopped the test process instead of
/// failing, so to see them fail run them one at a time.
final class TruncatedDyldCacheTests: XCTestCase {
    /// The cache file the tests cut: its header and tables, one mapping over
    /// them, then what no mapping covers — the local symbols and the code
    /// signature, in the order a cache in one file keeps them.
    private enum Layout {
        static let mappingTableOffset = 0x400
        static let mappingWithSlideTableOffset = 0x500
        static let subCacheTableOffset = 0x600
        static let mappedByteCount = 0x8000
        static let localSymbolsOffset = 0x8000
        static let localSymbolsByteCount = 0x4000
        static let codeSignatureOffset = 0xC000
        static let codeSignatureByteCount = 0x4000
        static let fileByteCount = 0x10000
    }

    private static let subCacheSuffixes = [".01", ".02"]

    private var temporaryDirectory: URL!

    private var cacheURL: URL {
        temporaryDirectory.appendingPathComponent("dyld_shared_cache_arm64e", isDirectory: false)
    }

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TruncatedDyldCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    // MARK: - Fixture

    private static func makeCacheFile(
        subCacheSuffixes: [String] = [],
        symbolFileUUID: UUID? = nil
    ) -> Data {
        var bytes = Data(repeating: 0, count: Layout.fileByteCount)
        func write<Value>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value) { source in
                bytes.replaceSubrange(offset ..< offset + source.count, with: source)
            }
        }

        var header = dyld_cache_header()
        withUnsafeMutableBytes(of: &header.magic) { magic in
            magic.copyBytes(from: "dyld_v1  arm64e".utf8)
        }
        header.cputype = CPU_TYPE_ARM64
        header.cpusubtype = CPU_SUBTYPE_ARM64E
        header.mappingOffset = numericCast(Layout.mappingTableOffset)
        header.mappingCount = 1
        header.mappingWithSlideOffset = numericCast(Layout.mappingWithSlideTableOffset)
        header.mappingWithSlideCount = 1
        header.localSymbolsOffset = numericCast(Layout.localSymbolsOffset)
        header.localSymbolsSize = numericCast(Layout.localSymbolsByteCount)
        header.codeSignatureOffset = numericCast(Layout.codeSignatureOffset)
        header.codeSignatureSize = numericCast(Layout.codeSignatureByteCount)
        header.sharedRegionStart = 0x1_8000_0000
        if let symbolFileUUID { header.symbolFileUUID = symbolFileUUID.uuid }
        header.subCacheArrayOffset = numericCast(Layout.subCacheTableOffset)
        header.subCacheArrayCount = numericCast(subCacheSuffixes.count)
        write(header, at: 0)

        var mapping = dyld_cache_mapping_info()
        mapping.address = 0x1_8000_0000
        mapping.size = numericCast(Layout.mappedByteCount)
        write(mapping, at: Layout.mappingTableOffset)

        var mappingWithSlide = dyld_cache_mapping_and_slide_info()
        mappingWithSlide.address = 0x1_8000_0000
        mappingWithSlide.size = numericCast(Layout.mappedByteCount)
        write(mappingWithSlide, at: Layout.mappingWithSlideTableOffset)

        for (index, suffix) in subCacheSuffixes.enumerated() {
            var entry = dyld_subcache_entry()
            withUnsafeMutableBytes(of: &entry.fileSuffix) { fileSuffix in
                fileSuffix.copyBytes(from: suffix.utf8)
            }
            write(entry, at: Layout.subCacheTableOffset + index * MemoryLayout<dyld_subcache_entry>.size)
        }
        return bytes
    }

    /// Writes a cache in one file that ends after `byteCount` bytes.
    private func writeCache(cutAt byteCount: Int = Layout.fileByteCount) throws {
        try Self.makeCacheFile().prefix(byteCount).write(to: cacheURL)
    }

    /// Writes a cache of three files, its first sub-cache cut to `byteCount`
    /// bytes, and returns that sub-cache's URL.
    @discardableResult
    private func writeSplitCache(firstSubCacheCutAt byteCount: Int = Layout.fileByteCount) throws -> URL {
        try Self.makeCacheFile(subCacheSuffixes: Self.subCacheSuffixes).write(to: cacheURL)
        for suffix in Self.subCacheSuffixes {
            try Self.makeCacheFile().write(to: URL(fileURLWithPath: cacheURL.path + suffix))
        }
        let firstSubCacheURL = URL(fileURLWithPath: cacheURL.path + Self.subCacheSuffixes[0])
        try Self.makeCacheFile().prefix(byteCount).write(to: firstSubCacheURL)
        return firstSubCacheURL
    }

    /// Checks that `body` throws Foundation's error for a file whose contents
    /// are not whole, and that the error names the file at `url`.
    private func assertThrowsCorruptFile<Value>(
        at url: URL,
        line: UInt = #line,
        _ body: () throws -> Value
    ) {
        XCTAssertThrowsError(try body(), line: line) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile, "\(error)", line: line)
            XCTAssertEqual((error as? CocoaError)?.filePath, url.path, "\(error)", line: line)
        }
    }

    // MARK: - One file

    func testWholeCacheOpens() throws {
        try writeCache()

        let cache = try DyldCache(url: cacheURL)
        XCTAssertEqual(cache.mappingInfos?.count, 1)
        XCTAssertEqual(cache.mappingAndSlideInfos?.count, 1)
        XCTAssertNotNil(cache.localSymbolsInfo)
        XCTAssertNotNil(cache.codeSign)
        XCTAssertEqual(try FullDyldCache(url: cacheURL).mappingInfos?.count, 1)
    }

    func testEmptyCacheFileThrows() throws {
        try writeCache(cutAt: 0)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
    }

    func testCacheCutInsideItsHeaderThrows() throws {
        try writeCache(cutAt: 0x100)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
        assertThrowsCorruptFile(at: cacheURL) { try FullDyldCache(url: cacheURL) }
    }

    /// A small file of another kind is no damaged cache.
    func testShortFileOfAnotherKindThrowsInvalidMagic() throws {
        try Data("#!/bin/sh\n".utf8).write(to: cacheURL)

        XCTAssertThrowsError(try DyldCache(url: cacheURL)) { error in
            guard case .invalidMagic? = error as? MachOKitError else { return XCTFail("\(error)") }
        }
    }

    func testCacheCutBeforeItsMappingTableThrows() throws {
        try writeCache(cutAt: Layout.mappingTableOffset)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
    }

    func testCacheCutBeforeItsMappingAndSlideTableThrows() throws {
        try writeCache(cutAt: Layout.mappingWithSlideTableOffset)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
    }

    func testCacheCutInsideAMappingThrows() throws {
        try writeCache(cutAt: Layout.mappedByteCount / 2)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
        assertThrowsCorruptFile(at: cacheURL) { try FullDyldCache(url: cacheURL) }
    }

    /// A cache keeps its local symbols in a `.symbols` file no mapping of
    /// which covers them, so its mappings do not tell that it was cut off.
    func testCacheCutInsideItsLocalSymbolsThrows() throws {
        try writeCache(cutAt: Layout.localSymbolsOffset + Layout.localSymbolsByteCount / 2)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
    }

    /// Everything but the signature, the last thing in the file, can be read.
    func testCacheCutInsideItsCodeSignatureOpensWithoutOne() throws {
        try writeCache(cutAt: Layout.codeSignatureOffset + Layout.codeSignatureByteCount / 2)

        let cache = try DyldCache(url: cacheURL)
        XCTAssertNil(cache.codeSign)
        XCTAssertNotNil(cache.localSymbolsInfo)
    }

    /// A size that overflows added to its offset, which only a damaged file has.
    func testMappingWhoseEndOverflowsThrows() throws {
        var bytes = Self.makeCacheFile()
        let sizeOffset = Layout.mappingTableOffset + MemoryLayout<dyld_cache_mapping_info>.offset(of: \.size)!
        bytes.replaceSubrange(sizeOffset ..< sizeOffset + 8, with: repeatElement(0xFF, count: 8))
        let fileOffsetOffset = Layout.mappingTableOffset + MemoryLayout<dyld_cache_mapping_info>.offset(of: \.fileOffset)!
        bytes.replaceSubrange(fileOffsetOffset ..< fileOffsetOffset + 1, with: [0x10])
        try bytes.write(to: cacheURL)

        assertThrowsCorruptFile(at: cacheURL) { try DyldCache(url: cacheURL) }
    }

    // MARK: - Files beside the main one

    func testWholeSplitCacheOpens() throws {
        try writeSplitCache()

        let fullCache = try FullDyldCache(url: cacheURL)
        XCTAssertEqual(fullCache.urls.count, 3)
        XCTAssertEqual(fullCache.mappingInfos?.count, 3)
    }

    /// Only what reads the other files needs them: one file of a cache, the
    /// main one or another, opens by itself.
    func testOneFileOfASplitCacheOpensWithoutTheOthers() throws {
        let subCacheURL = try writeSplitCache()
        try FileManager.default.removeItem(at: URL(fileURLWithPath: cacheURL.path + Self.subCacheSuffixes[1]))

        let mainCache = try DyldCache(url: cacheURL)
        XCTAssertEqual(mainCache.mappingInfos?.count, 1)
        XCTAssertEqual(mainCache.subCaches?.map(\.fileSuffix), Self.subCacheSuffixes)
        XCTAssertNotNil(try mainCache.subCaches?.first { _ in true }?.subcache(for: mainCache))

        try FileManager.default.removeItem(at: cacheURL)
        XCTAssertEqual(try DyldCache(url: subCacheURL).mappingInfos?.count, 1)
    }

    /// Cut at a page boundary, so that the next file is mapped right after
    /// what is left and reads past the end answered its bytes.
    func testSubCacheCutInsideAMappingThrows() throws {
        let subCacheURL = try writeSplitCache(firstSubCacheCutAt: Layout.mappedByteCount / 2)

        assertThrowsCorruptFile(at: subCacheURL) { try FullDyldCache(url: cacheURL) }
        let mainCache = try DyldCache(url: cacheURL)
        assertThrowsCorruptFile(at: subCacheURL) {
            try mainCache.subCaches?.first { _ in true }?.subcache(for: mainCache)
        }
    }

    func testSubCacheCutInsideItsHeaderThrows() throws {
        let subCacheURL = try writeSplitCache(firstSubCacheCutAt: 0x100)

        assertThrowsCorruptFile(at: subCacheURL) { try FullDyldCache(url: cacheURL) }
    }

    func testEmptySubCacheThrows() throws {
        let subCacheURL = try writeSplitCache(firstSubCacheCutAt: 0)

        assertThrowsCorruptFile(at: subCacheURL) {
            // An empty file leaves `errno` as it was, and zero is no error.
            errno = 0
            return try FullDyldCache(url: cacheURL)
        }
    }

    /// A copy rarely stops at a page boundary, and the next file cannot be
    /// mapped at an address inside a page. Cut in its code signature, the file
    /// opens by itself.
    func testFileFollowedByAnotherThatEndsInsideAPageThrows() throws {
        let cutByteCount = Layout.codeSignatureOffset + 100
        let subCacheURL = try writeSplitCache(firstSubCacheCutAt: cutByteCount)

        XCTAssertNoThrow(try DyldCache(url: subCacheURL))
        assertThrowsCorruptFile(at: subCacheURL) { try FullDyldCache(url: cacheURL) }

        try writeSplitCache()
        try Self.makeCacheFile(subCacheSuffixes: Self.subCacheSuffixes).prefix(cutByteCount).write(to: cacheURL)
        assertThrowsCorruptFile(at: cacheURL) { try FullDyldCache(url: cacheURL) }
    }

    /// Nothing is mapped after the last file.
    func testLastFileMayEndInsideAPage() throws {
        try writeSplitCache()
        let lastSubCacheURL = URL(fileURLWithPath: cacheURL.path + Self.subCacheSuffixes[1])
        try Self.makeCacheFile().prefix(Layout.codeSignatureOffset + 100).write(to: lastSubCacheURL)

        XCTAssertEqual(try FullDyldCache(url: cacheURL).urls.count, 3)
    }

    /// A cache has up to a hundred files; the error says which one is gone.
    func testMissingSubCacheThrowsAnErrorNamingIt() throws {
        let subCacheURL = try writeSplitCache()
        try FileManager.default.removeItem(at: subCacheURL)

        XCTAssertThrowsError(try FullDyldCache(url: cacheURL)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoSuchFile, "\(error)")
            XCTAssertEqual((error as? CocoaError)?.filePath, subCacheURL.path, "\(error)")
        }
    }

    func testSymbolFileCutInsideItsLocalSymbolsThrows() throws {
        try Self.makeCacheFile(symbolFileUUID: UUID()).write(to: cacheURL)
        let symbolFileURL = URL(fileURLWithPath: cacheURL.path + ".symbols")
        try Self.makeCacheFile()
            .prefix(Layout.localSymbolsOffset + Layout.localSymbolsByteCount / 2)
            .write(to: symbolFileURL)

        let cache = try DyldCache(url: cacheURL)
        assertThrowsCorruptFile(at: symbolFileURL) { try cache.symbolCache }
    }

    // MARK: - Ahead-of-time cache

    /// Its header and three mappings, the first of them over the code
    /// fragments, then the code signature.
    private static let aotMappedByteCount = 0x4000
    private static let aotCodeSignatureByteCount = 0x1000

    private static func makeAotCacheFile() -> Data {
        var bytes = Data(repeating: 0, count: aotMappedByteCount + aotCodeSignatureByteCount)
        var header = aot_cache_header()
        withUnsafeMutableBytes(of: &header.magic) { magic in
            magic.copyBytes(from: "AotCache".utf8)
        }
        header.header_size = numericCast(AotCacheHeader.layoutSize + 3 * DyldCacheMappingInfo.layoutSize)
        header.code_signature_offset = numericCast(aotMappedByteCount)
        header.code_signature_size = numericCast(aotCodeSignatureByteCount)
        withUnsafeBytes(of: header) { source in
            bytes.replaceSubrange(0 ..< source.count, with: source)
        }
        var mapping = dyld_cache_mapping_info()
        mapping.size = numericCast(aotMappedByteCount)
        withUnsafeBytes(of: mapping) { source in
            bytes.replaceSubrange(AotCacheHeader.layoutSize ..< AotCacheHeader.layoutSize + source.count, with: source)
        }
        return bytes
    }

    private func writeAotCache(cutAt byteCount: Int) throws -> URL {
        let url = temporaryDirectory.appendingPathComponent("aot_shared_cache", isDirectory: false)
        try Self.makeAotCacheFile().prefix(byteCount).write(to: url)
        return url
    }

    func testWholeAotCacheOpens() throws {
        let cache = try AotCache(url: try writeAotCache(cutAt: .max))

        XCTAssertEqual(cache.mappingInfos.count, 3)
        XCTAssertNotNil(cache.codeSign)
        _ = cache.codeFragments
    }

    func testAotCacheCutInsideItsHeaderThrows() throws {
        let url = try writeAotCache(cutAt: 8)

        assertThrowsCorruptFile(at: url) { try AotCache(url: url) }
    }

    func testAotCacheCutBeforeItsMappingsThrows() throws {
        let url = try writeAotCache(cutAt: AotCacheHeader.layoutSize)

        assertThrowsCorruptFile(at: url) { try AotCache(url: url) }
    }

    func testAotCacheCutInsideItsCodeFragmentsThrows() throws {
        let url = try writeAotCache(cutAt: Self.aotMappedByteCount / 2)

        assertThrowsCorruptFile(at: url) { try AotCache(url: url) }
    }

    func testAotCacheCutInsideItsCodeSignatureOpensWithoutOne() throws {
        let url = try writeAotCache(cutAt: Self.aotMappedByteCount + Self.aotCodeSignatureByteCount / 2)

        XCTAssertNil(try AotCache(url: url).codeSign)
    }
}

/// No cache Apple ships may be taken for one that was cut off.
final class WholeDyldCacheOpeningTests: XCTestCase {
    func testEveryFileOfTheHostCacheOpens() throws {
        let mainCache = try XCTUnwrap(DyldCache.host)
        let subCacheSuffixes = try XCTUnwrap(mainCache.subCaches).map(\.fileSuffix)

        XCTAssertFalse(subCacheSuffixes.isEmpty)
        for suffix in subCacheSuffixes {
            let url = URL(fileURLWithPath: mainCache.url.path + suffix)
            XCTAssertNoThrow(try DyldCache(url: url), url.lastPathComponent)
        }
        XCTAssertEqual(try FullDyldCache(url: mainCache.url).urls.count, subCacheSuffixes.count + 1)
    }

    /// Opens every cache file under a directory of caches of other systems,
    /// each by itself, and each main file with those beside it. Reads headers
    /// alone.
    func testEveryArchivedCacheOpensIfConfigured() throws {
        guard let path = ProcessInfo.processInfo.environment["MACHOKIT_TEST_DYLD_CACHE_DIRECTORY"], !path.isEmpty else {
            throw XCTSkip("Set MACHOKIT_TEST_DYLD_CACHE_DIRECTORY to a directory of dyld caches.")
        }
        let files = try XCTUnwrap(FileManager.default.enumerator(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey]
        ))
        var openedFileCount = 0
        for case let url as URL in files {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  try Self.startsWithCacheMagic(url) else {
                continue
            }
            do {
                let cache = try DyldCache(url: url)
                openedFileCount += 1
                if cache.header.subCacheArrayCount > 0 {
                    _ = try FullDyldCache(url: url)
                }
            } catch {
                XCTFail("\(url.path): \(error)")
            }
        }
        XCTAssertGreaterThan(openedFileCount, 0)
    }

    private static func startsWithCacheMagic(_ url: URL) throws -> Bool {
        let fileHandle = try FileHandle(forReadingFrom: url)
        defer { fileHandle.closeFile() }
        return fileHandle.readData(ofLength: 7) == Data("dyld_v1".utf8)
    }
}

/// `loadFromFile(url:)` is handed whatever a user names on a command line. It
/// read the magic through a `FileHandle`, which raises an Objective-C
/// exception for what it cannot seek in or read, and required four bytes.
final class UnreadableFileLoadingTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnreadableFileLoadingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func writeFile(_ bytes: [UInt8]) throws -> URL {
        let url = temporaryDirectory.appendingPathComponent("Input")
        try Data(bytes).write(to: url)
        return url
    }

    private func assertThrowsInvalidMagic(loading url: URL, line: UInt = #line) {
        XCTAssertThrowsError(try MachOKit.loadFromFile(url: url), line: line) { error in
            guard case .invalidMagic? = error as? MachOKitError else {
                return XCTFail("\(error)", line: line)
            }
        }
    }

    /// What a shell's `<(cat file)` names: nothing can be read twice from it,
    /// nor from its middle.
    func testPipeThrows() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data([0xCF, 0xFA, 0xED, 0xFE] + [UInt8](repeating: 0, count: 0x100)))
        try pipe.fileHandleForWriting.close()
        let url = URL(fileURLWithPath: "/dev/fd/\(pipe.fileHandleForReading.fileDescriptor)")

        XCTAssertThrowsError(try MachOKit.loadFromFile(url: url)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ESPIPE, "\(error)")
        }
        XCTAssertThrowsError(try DyldCache(url: url)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ESPIPE, "\(error)")
        }
        withExtendedLifetime(pipe) {}
    }

    func testMissingFileThrowsAnErrorNamingIt() throws {
        let url = temporaryDirectory.appendingPathComponent("Missing")

        XCTAssertThrowsError(try MachOKit.loadFromFile(url: url)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoSuchFile, "\(error)")
            XCTAssertEqual((error as? CocoaError)?.filePath, url.path, "\(error)")
        }
    }

    func testFileWithoutReadPermissionThrowsAnErrorNamingIt() throws {
        try XCTSkipIf(getuid() == 0, "root reads every file")
        let url = try writeFile([0xCF, 0xFA, 0xED, 0xFE])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)

        XCTAssertThrowsError(try MachOKit.loadFromFile(url: url)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission, "\(error)")
            XCTAssertEqual((error as? CocoaError)?.filePath, url.path, "\(error)")
        }
    }

    func testDirectoryThrows() throws {
        XCTAssertThrowsError(try MachOKit.loadFromFile(url: temporaryDirectory))
    }

    func testEmptyFileThrows() throws {
        assertThrowsInvalidMagic(loading: try writeFile([]))
    }

    func testFileShorterThanAMagicThrows() throws {
        assertThrowsInvalidMagic(loading: try writeFile([0xCF, 0xFA]))
    }

    func testFatFileCutInsideItsHeaderThrows() throws {
        assertThrowsInvalidMagic(loading: try writeFile([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00]))
    }

    func testMachOFileCutInsideItsHeaderThrows() throws {
        assertThrowsInvalidMagic(loading: try writeFile([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00]))
    }
}
