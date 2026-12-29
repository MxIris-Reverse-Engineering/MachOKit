//
//  MachOLoadedTests.swift
//  MachOKit
//
//

import XCTest
import MachOKit

#if canImport(Darwin)
/// `MachOLoaded` is another name of `MachOImage`: everything that is declared
/// for one can be used through the other.
final class MachOLoadedTests: XCTestCase {
    func testALoadedImageIsReadUnderTheNewName() throws {
        let foundation = try XCTUnwrap(MachOLoaded(name: "Foundation"))
        let sameImage = MachOLoaded(ptr: foundation.ptr.assumingMemoryBound(to: mach_header.self))

        XCTAssertEqual(sameImage.header.fileType, .dylib)
        XCTAssertTrue(try XCTUnwrap(sameImage.path).hasSuffix("/Foundation"))
        XCTAssertEqual(MachOLoaded.image(for: foundation.ptr)?.ptr, foundation.ptr)
    }

    func testAnExtensionOfEitherNameIsOneOfBoth() throws {
        let loaded = try XCTUnwrap(MachOLoaded(name: "Foundation"))
        let image: MachOImage = loaded

        XCTAssertEqual(image.addressUnderTheNewName, loaded.ptr)
        XCTAssertEqual(loaded.addressUnderTheOldName, image.ptr)
    }
}

extension MachOLoaded {
    fileprivate var addressUnderTheNewName: UnsafeRawPointer { ptr }
}

extension MachOImage {
    fileprivate var addressUnderTheOldName: UnsafeRawPointer { ptr }
}
#endif
