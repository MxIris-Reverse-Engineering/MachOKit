import Foundation

extension MachOFile {
    /// Every `LC_FILESET_ENTRY` load command of this Mach-O file, in load command order.
    public var filesetEntries: [FilesetEntryCommand] {
        loadCommands.compactMap { command in
            if case let .filesetEntry(entry) = command {
                entry
            } else {
                nil
            }
        }
    }

    /// Opens the embedded Mach-O image described by `entry`, sharing this fileset's
    /// memory mapping and delegating chained fixups to `self`.
    public func filesetMachOFile(for entry: FilesetEntryCommand) throws -> MachOFile {
        guard let offset = Int(exactly: entry.unsignedFileOffset) else {
            throw MachOKitError.invalidMagic
        }
        return try MachOFile(
            url: url,
            imagePath: entry.entryId(in: self),
            headerStartOffsetInFileset: offset,
            fileset: self
        )
    }

    /// Opens every embedded Mach-O image listed by `filesetEntries`.
    public func filesetMachOFiles() throws -> [MachOFile] {
        try filesetEntries.map { entry in
            try filesetMachOFile(for: entry)
        }
    }
}
