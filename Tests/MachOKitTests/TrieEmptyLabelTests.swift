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
        // Which names are found; a first node with content is returned twice for now
        XCTAssertEqual(Set(trie.search(byKeyPrefix: "_f_").map(\.name)), ["_f_x"])
        XCTAssertEqual(Set(trie.search(byKeyPrefix: "_f").map(\.name)), ["_f", "_f_x"])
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

    func testFindsNamesAtAndBelowAnEmptyLabelBesideASibling() {
        // An empty label begins every name, so names written after it are put below it.
        // offset 0:  root, children: "_f" -> 6
        // offset 6:  "_f", not a symbol, children: "_x" -> 14, "" -> 18
        // offset 14: "_f_x", regular export at 0x20
        // offset 18: "_f", regular export at 0x10, children: "y" -> 25
        // offset 25: "_fy", regular export at 0x30
        let trie = fileTrie([
            0x00, 0x01, 0x5F, 0x66, 0x00, 0x06,
            0x00, 0x02, 0x5F, 0x78, 0x00, 0x0E, 0x00, 0x12,
            0x02, 0x00, 0x20, 0x00,
            0x02, 0x00, 0x10, 0x01, 0x79, 0x00, 0x19,
            0x02, 0x00, 0x30, 0x00
        ])
        XCTAssertEqual(trie.exportedSymbols.map(\.name), ["_f_x", "_f", "_fy"])
        XCTAssertEqual(trie.search(by: "_f")?.offset, 0x10)
        XCTAssertEqual(trie.search(by: "_f_x")?.offset, 0x20)
        XCTAssertEqual(trie.search(by: "_fy")?.offset, 0x30)
        XCTAssertNil(trie._search(by: "_fz"))
    }

    func testFindsANameThatOtherNamesBeginWithInTheTriesOfADyldCache() {
        // offset 0:  root, children: "/a" -> 6
        // offset 6:  "/a", without content, children: "/b" -> 14, "" -> 17
        // offset 14: "/a/b", 7
        // offset 17: "/a", 5
        let bytes = Data([
            0x00, 0x01, 0x2F, 0x61, 0x00, 0x06,
            0x00, 0x02, 0x2F, 0x62, 0x00, 0x0E, 0x00, 0x11,
            0x01, 0x07, 0x00,
            0x01, 0x05, 0x00
        ])
        let dylibs = DataTrieTree<DylibsTrieNodeContent>(data: bytes)
        XCTAssertEqual(dylibs.search(by: "/a")?.index, 5)
        XCTAssertEqual(dylibs.search(by: "/a/b")?.index, 7)
        let programs = DataTrieTree<ProgramsTrieNodeContent>(data: bytes)
        XCTAssertEqual(programs.search(by: "/a")?.offset, 5)
        XCTAssertEqual(programs.search(by: "/a/b")?.offset, 7)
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
