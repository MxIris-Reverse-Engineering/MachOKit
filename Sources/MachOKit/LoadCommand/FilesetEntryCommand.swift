//
//  FilesetEntryCommand.swift
//  MachOKit
//
//  Created by p-x9 on 2025/12/13
//  
//

internal import FileIOBinary
public struct FilesetEntryCommand: LoadCommandWrapper {
    public typealias Layout = fileset_entry_command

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

extension FilesetEntryCommand {
    public var virtualMemoryAddress: Int {
        numericCast(layout.vmaddr)
    }

    /// `vmaddr` as the load command stores it, without trapping above `Int.max`.
    public var unsignedVirtualMemoryAddress: UInt64 {
        layout.vmaddr
    }

    public var fileOffset: Int {
        numericCast(layout.fileoff)
    }

    /// `fileoff` as the load command stores it.
    public var unsignedFileOffset: UInt64 {
        layout.fileoff
    }
}

extension FilesetEntryCommand {
    public func entryId(cmdsStart: UnsafeRawPointer) -> String {
        let ptr = cmdsStart
            .advanced(by: offset)
            .advanced(by: Int(layout.entry_id.offset))
            .assumingMemoryBound(to: CChar.self)
        return String(cString: ptr)
    }
}

extension FilesetEntryCommand {
    public func entryId(in machO: MachOFile) -> String {
        let offset = machO.cmdsStartOffset + offset + Int(layout.entry_id.offset)
        return machO.fileHandle.readString(
            offset: numericCast(offset),
            size: Int(layout.cmdsize) - layoutSize
        ) ?? ""
    }
}
