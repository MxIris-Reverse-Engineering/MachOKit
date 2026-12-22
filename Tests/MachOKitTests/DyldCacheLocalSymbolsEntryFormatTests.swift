import Foundation
import XCTest
@testable import MachOKit
import MachOKitC

/// Covers which layout the entries of a dyld cache's unmapped local symbols
/// have.
///
/// A cache whose header reaches `symbolFileUUID` (iOS 15 on) lists each image
/// with a 64-bit offset from the start of the shared region, an older one with
/// a 32-bit offset into the cache file. The architecture says nothing about
/// it: arm64e caches exist in both forms, and so does the 64-bit form on 32-bit
/// watchOS.
final class DyldCacheLocalSymbolsEntryFormatTests: XCTestCase {
    /// `mappingOffset` of an iOS 14.0 arm64e cache.
    private static let mappingOffsetBeforeSymbolFiles: UInt32 = 0x140

    /// `mappingOffset` of an iOS 15.0 arm64e cache.
    private static let mappingOffsetWithSymbolFiles: UInt32 = 0x1C8

    private static let archivedCachesURL = URL(fileURLWithPath: "/Volumes/DyldSharedCaches", isDirectory: true)

    // MARK: - Synthetic caches

    func testA64BitCacheBeforeSymbolFilesHas12ByteEntries() throws {
        let cache = try makeCache(magic: "dyld_v1  arm64e", mappingOffset: Self.mappingOffsetBeforeSymbolFiles, entrySize: 12)
        let info = try XCTUnwrap(cache.localSymbolsInfo)

        XCTAssertFalse(info.is64BitEntryFormat(in: cache))
        XCTAssertNil(info.entries64(in: cache))
        XCTAssertEqual(info.entries(in: cache).map(\.dylibOffset), [0x1000, 0x2000, 0x3000])
        XCTAssertEqual(info.entries(in: cache).map(\.nlistStartIndex), [0, 5, 12])
        XCTAssertEqual(info.entries(in: cache).map(\.nlistCount), [5, 7, 9])
    }

    func testA64BitCacheWithASymbolFileHas16ByteEntries() throws {
        let cache = try makeCache(magic: "dyld_v1  arm64e", mappingOffset: Self.mappingOffsetWithSymbolFiles, entrySize: 16)
        let info = try XCTUnwrap(cache.localSymbolsInfo)

        XCTAssertTrue(info.is64BitEntryFormat(in: cache))
        XCTAssertNil(info.entries32(in: cache))
        XCTAssertEqual(info.entries(in: cache).map(\.nlistStartIndex), [0, 5, 12])
    }

    func testA32BitCacheWithASymbolFileHas16ByteEntries() throws {
        let cache = try makeCache(magic: "dyld_v1  armv7k", mappingOffset: Self.mappingOffsetWithSymbolFiles, entrySize: 16)
        let info = try XCTUnwrap(cache.localSymbolsInfo)

        XCTAssertTrue(info.is64BitEntryFormat(in: cache))
        XCTAssertEqual(info.entries(in: cache).map(\.nlistCount), [5, 7, 9])
    }

    /// A download or a copy cut short leaves one: `DyldCache.symbolCache` opens
    /// whatever lies beside the cache.
    func testAFileTooShortForAHeaderIsRefused() throws {
        for byteCount in [0, 16, 0x100] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("dyld_shared_cache_\(UUID().uuidString)")
            try Data(count: byteCount).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertThrowsError(try DyldCache(url: url), "\(byteCount) bytes")
        }
    }

    // MARK: - Archived caches

    /// Read in the wrong layout, the entries neither follow on from one
    /// another nor add up to the symbols there are.
    func testEntriesOfArchivedCachesCoverEverySymbolOnce() throws {
        var checkedCount = 0
        for path in [
            "iOS/10.0.1/dyld_shared_cache_armv7s",
            "iOS/13.0/dyld_shared_cache_arm64e",
            "iOS/14.0/dyld_shared_cache_arm64e",
            "iOS/15.0/dyld_shared_cache_arm64e",
            "iOS/26.0/dyld_shared_cache_arm64e",
            "watchOS/8.8.1/dyld_shared_cache_armv7k",
            "watchOS/26.6/dyld_shared_cache_arm64_32",
        ] {
            guard let (info, cache) = try archivedLocalSymbols(at: path) else { continue }
            var nextIndex = 0
            for entry in info.entries(in: cache) {
                XCTAssertEqual(entry.nlistStartIndex, nextIndex, path)
                guard entry.nlistStartIndex == nextIndex else { break }
                nextIndex += entry.nlistCount
            }
            XCTAssertEqual(nextIndex, Int(info.layout.nlistCount), path)
            checkedCount += 1
        }
        try XCTSkipIf(checkedCount == 0, "The archived dyld caches are not mounted")
    }

    func testAnImagesEntryHoldsSymbolsOfThatImage() throws {
        let path = "iOS/14.0/dyld_shared_cache_arm64e"
        guard let (info, cache) = try archivedLocalSymbols(at: path) else {
            throw XCTSkip("The archived dyld caches are not mounted")
        }
        let machO = try XCTUnwrap(cache.machOFiles().first { $0.imagePath.hasSuffix("/UIKitCore") })
        let entry = try XCTUnwrap(info.entry(for: machO, in: cache))
        let symbols = try XCTUnwrap(info.symbols64(in: cache))
        let segments = machO.segments64.filter { $0.segmentName != "__LINKEDIT" }

        XCTAssertGreaterThan(entry.nlistCount, 100_000)
        for index in stride(from: entry.nlistStartIndex, to: entry.nlistStartIndex + entry.nlistCount, by: 997) {
            let address = symbols[index].offset
            XCTAssertTrue(
                segments.contains { ($0.virtualMemoryAddress ..< $0.virtualMemoryAddress + $0.virtualMemorySize).contains(address) },
                symbols[index].name
            )
        }
    }

    // MARK: - Support

    /// The unmapped local symbols of an archived cache and the file they are
    /// in: the `.symbols` file, or the cache itself. `nil` when the archive is
    /// not mounted.
    private func archivedLocalSymbols(at path: String) throws -> (DyldCacheLocalSymbolsInfo, DyldCache)? {
        let url = Self.archivedCachesURL.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let mainCache = try DyldCache(url: url)
        let cache = try mainCache.symbolCache ?? mainCache
        return (try XCTUnwrap(cache.localSymbolsInfo, path), cache)
    }

    /// A cache file holding nothing but a header, one mapping and the entries
    /// of three images' local symbols.
    private func makeCache(magic: String, mappingOffset: UInt32, entrySize: Int) throws -> DyldCache {
        let localSymbolsOffset = 0x400
        let entries: [(imageOffset: UInt32, startIndex: UInt32, count: UInt32)] = [(0x1000, 0, 5), (0x2000, 5, 7), (0x3000, 12, 9)]
        let entriesOffset = UInt32(MemoryLayout<dyld_cache_local_symbols_info>.size)
        let nlistOffset = entriesOffset + UInt32(entrySize * entries.count)

        var bytes = Data(count: localSymbolsOffset)
        func write<Value>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value) { bytes.replaceSubrange(offset ..< offset + $0.count, with: $0) }
        }
        bytes.replaceSubrange(0 ..< magic.utf8.count, with: magic.utf8)
        write(mappingOffset, at: 0x10)
        write(UInt32(1), at: 0x14)
        write(UInt64(localSymbolsOffset), at: 0x48)
        write(UInt64(0x200), at: 0x50)

        func append<Value>(_ value: Value) {
            withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
        }
        for field in [nlistOffset, 21, nlistOffset, 0, entriesOffset, UInt32(entries.count)] { append(field) }
        for entry in entries {
            if entrySize == 16 { append(UInt64(entry.imageOffset)) } else { append(entry.imageOffset) }
            append(entry.startIndex)
            append(entry.count)
        }
        bytes.append(Data(count: 0x400))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dyld_shared_cache_\(UUID().uuidString)")
        try bytes.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try DyldCache(url: url)
    }
}
