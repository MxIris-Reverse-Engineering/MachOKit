//
//  NoteCommand.swift
//  MachOKit
//
//  Created by p-x9 on 2024/12/11
//  
//

import Foundation
internal import FileIO

public struct NoteCommand: LoadCommandWrapper {
    public typealias Layout = note_command

    public var layout: Layout
    public var offset: Int // offset from mach header trailing

    /// Creates a command wrapper from its C layout.
    /// - Parameter offset: Byte offset from the start of the load-command region,
    ///   immediately after the Mach-O header.
    public init(_ layout: Layout, offset: Int) {
        self.layout = layout
        self.offset = offset
    }
}

extension NoteCommand {
    public var dataOwner: String {
        .init(tuple: layout.data_owner)
    }

    /// The bytes this note describes, or empty data when they are not all in
    /// the file.
    public func data(in machO: MachOFile) -> Data {
        guard let noteOffset = Int(exactly: layout.offset),
              let length = Int(exactly: layout.size) else {
            return Data()
        }
        let (offset, overflow) = machO.headerStartOffset.addingReportingOverflow(noteOffset)
        guard !overflow else { return Data() }
        return (try? machO.fileHandle.readData(offset: offset, length: length)) ?? Data()
    }

    public func data(in machO: MachOImage) -> Data {
        .init(
            bytes: machO.ptr
                .advanced(by: numericCast(layout.offset)),
            count: numericCast(layout.size)
        )
    }
}
