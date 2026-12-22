import XCTest
import MachOKit
import MachOKitReadable

final class StabTests: XCTestCase {
    /// `N_LIB`, 0x68 in `<mach-o/stab.h>`: a dynamic library's file name.
    func testALibraryStabHasAName() throws {
        let stab = try XCTUnwrap(Stab(rawValue: 0x68))
        XCTAssertEqual(stab.rawValue, 0x68)
        XCTAssertEqual(stab.description, "N_LIB")
        XCTAssertEqual(stab.readableDescription, "Dynamic Library File Name")
        XCTAssertEqual(SymbolFlags(rawValue: 0x68).stab, stab)
    }
}
