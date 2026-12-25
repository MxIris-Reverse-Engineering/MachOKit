//
//  FileDescriptorReleaseTests.swift
//  MachOKit
//

import XCTest
@testable import MachOKit

/// Every file is mapped as a whole when it is opened, and read through the
/// mapping from then on. Its descriptor stayed open for as long as the object
/// lived: a process that opened the host's dyld cache held 82 of them on
/// macOS 27, a third of the 256 an application may have open by default — and
/// a client injected into an application spends that application's.
final class FileDescriptorReleaseTests: XCTestCase {
    /// How many of the process's open descriptors are files whose path starts
    /// with `pathPrefix` — not the whole count, which anything else running in
    /// the process changes.
    private func openDescriptorCount(ofFilesUnder pathPrefix: String) -> Int {
        var count = 0
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in 0 ..< getdtablesize() {
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { continue }
            if String(cString: buffer).hasPrefix(pathPrefix) { count += 1 }
        }
        return count
    }

    /// The path `F_GETPATH` gives a file opened at `url`.
    private func openedPath(of url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY)
        try XCTSkipIf(descriptor < 0, "cannot open \(url.path)")
        defer { close(descriptor) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        XCTAssertNotEqual(fcntl(descriptor, F_GETPATH, &buffer), -1)
        return String(cString: buffer)
    }

    func testOpenedHostCacheHoldsNoDescriptor() throws {
        let url = try XCTUnwrap(DyldCache.host?.url)
        let path = try openedPath(of: url)

        let fullCache = try FullDyldCache(url: url)
        XCTAssertGreaterThan(fullCache.urls.count, 1)
        XCTAssertEqual(openDescriptorCount(ofFilesUnder: path), 0)

        // Read from the main file and from a sub-cache through the mappings.
        let images = Array(fullCache.machOFiles().prefix(3)) + Array(fullCache.machOFiles().suffix(3))
        XCTAssertFalse(images.isEmpty)
        for image in images {
            XCTAssertFalse(image.imagePath.isEmpty)
            XCTAssertGreaterThan(Array(image.loadCommands).count, 0)
            XCTAssertNotNil(image.segments64.first { $0.segmentName == "__TEXT" })
        }
        XCTAssertEqual(openDescriptorCount(ofFilesUnder: path), 0)
    }

    func testOpenedCacheFilesHoldNoDescriptor() throws {
        let url = try XCTUnwrap(DyldCache.host?.url)
        let path = try openedPath(of: url)

        let cache = try DyldCache(url: url)
        let subCaches = try XCTUnwrap(cache.subCaches).prefix(4).map { entry in
            try entry.subcache(for: cache)
        }
        XCTAssertFalse(subCaches.isEmpty)
        XCTAssertNotNil(cache.mappingInfos)
        XCTAssertTrue(subCaches.allSatisfy { $0?.mappingInfos?.isEmpty == false })
        XCTAssertEqual(openDescriptorCount(ofFilesUnder: path), 0)
    }

    func testOpenedMachOFileHoldsNoDescriptor() throws {
        let url = URL(fileURLWithPath: "/bin/ls")
        let path = try openedPath(of: url)

        let slices: [MachOFile]
        switch try MachOKit.loadFromFile(url: url) {
        case .fat(let fatFile): slices = try fatFile.machOFiles()
        case .machO(let machO): slices = [machO]
        }
        XCTAssertFalse(slices.isEmpty)
        for slice in slices {
            XCTAssertGreaterThan(Array(slice.loadCommands).count, 0)
            XCTAssertGreaterThan(Array(slice.symbols).count, 0)
        }
        // The fat file reads its header through a handle of its own, which it
        // closes when it goes away.
        XCTAssertEqual(openDescriptorCount(ofFilesUnder: path), 0)
        withExtendedLifetime(slices) {}
    }
}
