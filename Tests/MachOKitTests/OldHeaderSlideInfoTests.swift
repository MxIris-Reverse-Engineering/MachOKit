//
//  OldHeaderSlideInfoTests.swift
//  MachOKit
//

import XCTest
@testable import MachOKit
import MachOKitC

/// The pointers of a dyld cache whose header has no table of mappings with
/// their slide infos: those of iOS 13 and before.
///
/// Such a header says where the slide info of its data mapping is in the two
/// fields since unused. They were not read, so every pointer of such a cache
/// resolved to `nil`: no class list, no selector reference, no `CFString`
/// led anywhere.
final class OldHeaderSlideInfoTests: XCTestCase {
    /// The cache the tests write: code, data and link edit, the slide info
    /// at the start of the last, as the cache builder laid them out.
    private enum Layout {
        /// The header of iOS 12 and 13, which ends before
        /// `mappingWithSlideOffset`, at 0x138.
        static let headerByteCount = 0x138
        static let mappingByteCount = 0x4000
        static let textAddress: UInt64 = 0x1_8000_0000
        static let dataAddress: UInt64 = 0x1_B000_0000
        static let linkEditAddress: UInt64 = 0x1_C000_0000
        static let dataOffset = 0x4000
        static let linkEditOffset = 0x8000
        static let fileByteCount = 0xC000
    }

    private var temporaryDirectory: URL!

    private var cacheURL: URL {
        temporaryDirectory.appendingPathComponent("dyld_shared_cache_arm64e", isDirectory: false)
    }

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldHeaderSlideInfoTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    // MARK: - Fixture

    /// Writes the cache, `slideInfo` at the start of its link edit and
    /// `slots` at the start of its data. An empty `slideInfo` leaves the
    /// header's fields zero, as in a cache that is not slid.
    private func writeCache(cpuSubtype: String, slideInfo: Data, slots: [UInt64]) throws {
        var bytes = Data(repeating: 0, count: Layout.fileByteCount)
        func write<Value>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value) { source in
                bytes.replaceSubrange(offset ..< offset + source.count, with: source)
            }
        }

        var header = dyld_cache_header()
        withUnsafeMutableBytes(of: &header.magic) { magic in
            magic.copyBytes(from: cpuSubtype.utf8)
        }
        header.mappingOffset = numericCast(Layout.headerByteCount)
        header.mappingCount = 3
        if !slideInfo.isEmpty {
            header.slideInfoOffsetUnused = numericCast(Layout.linkEditOffset)
            header.slideInfoSizeUnused = numericCast(slideInfo.count)
        }
        header.sharedRegionStart = Layout.textAddress
        write(header, at: 0)

        // Over what the header's type has past such a header's end.
        let mappings: [(address: UInt64, fileOffset: Int, protection: Int32)] = [
            (Layout.textAddress, 0, VM_PROT_READ | VM_PROT_EXECUTE),
            (Layout.dataAddress, Layout.dataOffset, VM_PROT_READ | VM_PROT_WRITE),
            (Layout.linkEditAddress, Layout.linkEditOffset, VM_PROT_READ),
        ]
        bytes.replaceSubrange(Layout.headerByteCount ..< 0x1000, with: Data(repeating: 0, count: 0x1000 - Layout.headerByteCount))
        for (index, mapping) in mappings.enumerated() {
            var info = dyld_cache_mapping_info()
            info.address = mapping.address
            info.size = numericCast(Layout.mappingByteCount)
            info.fileOffset = numericCast(mapping.fileOffset)
            info.maxProt = numericCast(mapping.protection)
            info.initProt = numericCast(mapping.protection)
            write(info, at: Layout.headerByteCount + index * MemoryLayout<dyld_cache_mapping_info>.size)
        }

        for (index, slot) in slots.enumerated() {
            write(slot, at: Layout.dataOffset + index * 8)
        }
        bytes.replaceSubrange(Layout.linkEditOffset ..< Layout.linkEditOffset + slideInfo.count, with: slideInfo)
        try bytes.write(to: cacheURL)
    }

    private static func bytes(of values: [any FixedWidthInteger]) -> Data {
        values.reduce(into: Data()) { data, value in
            func append(_ value: some FixedWidthInteger) {
                withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
            }
            append(value)
        }
    }

    /// `dyld_cache_slide_info2` of an arm64 cache: 16 KB pages, one page
    /// start, a delta in bits 40 to 55, nothing added to a value.
    private static var slideInfo2: Data {
        bytes(of: [UInt32(2), UInt32(0x4000), UInt32(40), UInt32(1), UInt32(42), UInt32(0), UInt64(0x00FF_FF00_0000_0000), UInt64(0), UInt16(0)])
    }

    /// `dyld_cache_slide_info3` of an arm64e cache: 16 KB pages, one page
    /// start, what an authenticated pointer counts from.
    private static var slideInfo3: Data {
        bytes(of: [UInt32(3), UInt32(0x4000), UInt32(1), UInt32(0), Layout.textAddress, UInt16(0)])
    }

    private func resolved(slotAt index: Int, in cache: DyldCache) -> UInt64? {
        cache.resolveOptionalRebase(at: numericCast(Layout.dataOffset + index * 8))
    }

    // MARK: - Tests

    func testMappingsCarryTheHeadersSlideInfo() throws {
        try writeCache(cpuSubtype: "dyld_v1   arm64", slideInfo: Self.slideInfo2, slots: [])

        let cache = try DyldCache(url: cacheURL)
        let mappings = try XCTUnwrap(cache.mappingAndSlideInfos)
        XCTAssertEqual(mappings.map(\.address), [Layout.textAddress, Layout.dataAddress, Layout.linkEditAddress])
        XCTAssertEqual(mappings.map(\.size), cache.mappingInfos?.map(\.size))
        XCTAssertEqual(mappings.map(\.fileOffset), cache.mappingInfos?.map(\.fileOffset))
        XCTAssertEqual(mappings.map(\.mappingName), ["__TEXT", "__DATA", "__LINKEDIT"])
        // The data mapping's alone.
        XCTAssertEqual(mappings.map(\.slideInfoFileOffset), [0, numericCast(Layout.linkEditOffset), 0])
        XCTAssertEqual(mappings.map(\.slideInfoFileSize), [0, numericCast(Self.slideInfo2.count), 0])
        XCTAssertEqual(mappings[1].slideInfoVersion(in: cache), .v2)
    }

    /// The second version, of arm64 caches: a delta to the next pointer in
    /// the bits no address of the cache uses.
    func testPointersOfTheSecondVersionResolve() throws {
        try writeCache(cpuSubtype: "dyld_v1   arm64", slideInfo: Self.slideInfo2, slots: [0x0000_0201_B846_1860, 0x0000_0401_81AB_47A7, 0])

        let cache = try DyldCache(url: cacheURL)
        XCTAssertEqual(resolved(slotAt: 0, in: cache), 0x1_B846_1860)
        XCTAssertEqual(resolved(slotAt: 1, in: cache), 0x1_81AB_47A7)
        XCTAssertNil(resolved(slotAt: 2, in: cache))
    }

    /// The third, of arm64e caches: plain pointers, and authenticated ones
    /// counted from the start of the region.
    func testPointersOfTheThirdVersionResolve() throws {
        try writeCache(cpuSubtype: "dyld_v1  arm64e", slideInfo: Self.slideInfo3, slots: [0x0008_0001_CB71_1D50, 0x8009_A1B2_0000_4321])

        let cache = try DyldCache(url: cacheURL)
        XCTAssertEqual(resolved(slotAt: 0, in: cache), 0x1_CB71_1D50)
        XCTAssertEqual(resolved(slotAt: 1, in: cache), Layout.textAddress + 0x4321)
    }

    /// A full cache's mappings are its files' put together.
    func testAFullCacheResolvesTheSame() throws {
        try writeCache(cpuSubtype: "dyld_v1  arm64e", slideInfo: Self.slideInfo3, slots: [0x0008_0001_CB71_1D50])

        let cache = try FullDyldCache(url: cacheURL)
        XCTAssertEqual(cache.mappingAndSlideInfos?.count, 3)
        XCTAssertEqual(cache.resolveOptionalRebase(at: numericCast(Layout.dataOffset)), 0x1_CB71_1D50)
    }

    /// With no slide info a slot holds its pointer as it is.
    func testACacheThatIsNotSlidResolvesToTheWord() throws {
        try writeCache(cpuSubtype: "dyld_v1   arm64", slideInfo: Data(), slots: [0x1_B846_1860])

        let cache = try DyldCache(url: cacheURL)
        XCTAssertEqual(cache.mappingAndSlideInfos?.map(\.slideInfoFileOffset), [0, 0, 0])
        XCTAssertEqual(resolved(slotAt: 0, in: cache), 0x1_B846_1860)
    }

    /// The first slots of Foundation's class list and selector references in
    /// two archived caches, and where a reader sharing no code with this
    /// package has them lead. Skipped where the caches are not archived.
    func testArchivedCachesResolve() throws {
        let archive = URL(fileURLWithPath: "/Volumes/DyldSharedCaches/iOS", isDirectory: true)
        let samples: [(path: String, targetsByFileOffset: [UInt64: UInt64])] = [
            ("12.5/dyld_shared_cache_arm64", [
                0x2F24_DDC8: 0x1_B846_1860, 0x2F24_DDD0: 0x1_BA70_7400,
                0x3645_52B8: 0x1_ADDC_E266, 0x2F22_C0D8: 0x1_81AB_47A7,
            ]),
            ("12.0/dyld_shared_cache_arm64e", [
                0x2F8D_BE98: 0x1_B870_28D8, 0x2F8D_BEA0: 0x1_BAB0_F840,
                0x366F_2D50: 0x1_AECF_F822, 0x2F8B_A1E8: 0x1_81AF_DEF5,
            ]),
        ]
        let archived = samples.filter { FileManager.default.fileExists(atPath: archive.appendingPathComponent($0.path).path) }
        try XCTSkipIf(archived.isEmpty, "no archived cache of iOS 12")
        for sample in archived {
            let cache = try FullDyldCache(url: archive.appendingPathComponent(sample.path))
            for (fileOffset, target) in sample.targetsByFileOffset {
                XCTAssertEqual(cache.resolveOptionalRebase(at: fileOffset), target, "\(sample.path) at \(String(fileOffset, radix: 16))")
            }
        }
    }
}
