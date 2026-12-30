//
//  TrieEmptyLabelTests.swift
//  MachOKit
//

import XCTest
@_spi(Support) @testable import MachOKit

/// Tries of an old ld, which writes a name that other names begin with as a
/// child with an empty label, and leaves the node the name ends at without
/// content. `dyld` steps into that child; so has a lookup by name.
final class TrieEmptyLabelTests: XCTestCase {
    // offset 0:  root, children: "_f" -> 6
    // offset 6:  "_f", not a symbol, children: "_x" -> 14, "" -> 18
    // offset 14: "_f_x", regular export at 0x20
    // offset 18: "_f", regular export at 0x10
    private let emptyLabelLast: [UInt8] = [
        0x00, 0x01, 0x5F, 0x66, 0x00, 0x06,
        0x00, 0x02, 0x5F, 0x78, 0x00, 0x0E, 0x00, 0x12,
        0x02, 0x00, 0x20, 0x00,
        0x02, 0x00, 0x10, 0x00
    ]

    // The same, with the empty label ahead of its sibling
    private let emptyLabelFirst: [UInt8] = [
        0x00, 0x01, 0x5F, 0x66, 0x00, 0x06,
        0x00, 0x02, 0x00, 0x12, 0x5F, 0x78, 0x00, 0x0E,
        0x02, 0x00, 0x20, 0x00,
        0x02, 0x00, 0x10, 0x00
    ]

    private func fileTrie(_ bytes: [UInt8]) -> DataTrieTree<ExportTrieNodeContent> {
        .init(data: Data(bytes))
    }

    func testFindsANameThatOtherNamesBeginWith() {
        let trie = fileTrie(emptyLabelLast)
        XCTAssertEqual(trie.exportedSymbols.map(\.name), ["_f_x", "_f"])
        XCTAssertEqual(trie._search(by: "_f")?.offset, 18)
        XCTAssertEqual(trie.search(by: "_f")?.offset, 0x10)
        XCTAssertEqual(trie.search(by: "_f_x")?.offset, 0x20)
    }

    func testFindsANameThatOtherNamesBeginWithInMemory() {
        emptyLabelLast.withUnsafeBytes {
            let trie = MemoryTrieTree<ExportTrieNodeContent>(
                basePointer: $0.baseAddress!,
                size: $0.count
            )
            XCTAssertEqual(trie.search(by: "_f")?.offset, 0x10)
            XCTAssertEqual(trie.search(by: "_f_x")?.offset, 0x20)
        }
    }

    func testAnEmptyLabelAheadOfItsSiblingsHidesNoneOfThem() {
        let trie = fileTrie(emptyLabelFirst)
        XCTAssertEqual(trie.search(by: "_f")?.offset, 0x10)
        XCTAssertEqual(trie.search(by: "_f_x")?.offset, 0x20)
        XCTAssertEqual(trie.search(byKeyPrefix: "_f_").map(\.name), ["_f_x"])
        XCTAssertEqual(trie.search(byKeyPrefix: "_f").map(\.name), ["_f", "_f_x"])
    }

    func testANameTheTrieDoesNotHaveIsNotFound() {
        for bytes in [emptyLabelLast, emptyLabelFirst] {
            let trie = fileTrie(bytes)
            for name in ["_", "_g", "_f_", "_fx", "_f_xy"] {
                XCTAssertNil(trie._search(by: name), name)
            }
        }
    }

    func testFindsANameBelowAnEmptyLabel() {
        // offset 0:  root, children: "a" -> 5
        // offset 5:  "a", children: "" -> 9
        // offset 9:  "a", children: "x" -> 14
        // offset 14: "ax", regular export at 0x10
        let trie = fileTrie([
            0x00, 0x01, 0x61, 0x00, 0x05,
            0x00, 0x01, 0x00, 0x09,
            0x00, 0x01, 0x78, 0x00, 0x0E,
            0x02, 0x00, 0x10, 0x00
        ])
        XCTAssertEqual(trie.exportedSymbols.map(\.name), ["ax"])
        XCTAssertEqual(trie.search(by: "ax")?.offset, 0x10)
        XCTAssertNil(trie._search(by: "a"))
    }

    func testStopsAtAnEmptyLabelThatLeadsBack() {
        // offset 0: root, children: "a" -> 5
        // offset 5: "a", children: "" -> 5 (self)
        let trie = fileTrie([
            0x00, 0x01, 0x61, 0x00, 0x05,
            0x00, 0x01, 0x00, 0x05
        ])
        XCTAssertNil(trie._search(by: "a"))
        XCTAssertNil(trie._search(by: "ab"))
        XCTAssertTrue(trie._search(byKeyPrefix: "ab").isEmpty)
    }
}
