import Foundation
#if compiler(>=6.0) || (compiler(>=5.10) && hasFeature(AccessLevelOnImport))
internal import FileIO
#else
@_implementationOnly import FileIO
#endif

/// Represents a Mach-O file that may be a single-architecture Mach-O or a fat (universal) binary.
public enum File {
    /// single binary
    case machO(MachOFile)
    /// fat (universal) binary
    case fat(FatFile)
}

/// Errors that can occur while parsing or loading Mach-O files.
public enum MachOKitError: LocalizedError, Sendable {
    case invalidMagic
    case invalidCpuType
}

/// Loads a Mach-O or fat (universal) binary from the specified file URL.
///
/// - Parameter url: The file URL to read.
/// - Returns: A parsed `File` representing either a Mach-O or fat binary.
/// - Throws: `MachOKitError.invalidMagic` when the magic value is not recognized
///           or the file is too short to hold one, a `CocoaError` with the
///           path when the file is not there or may not be read, `POSIXError`
///           when it cannot be mapped, as a pipe or a directory, or any error
///           thrown while reading or parsing the file.
public func loadFromFile(url: URL) throws -> File {
    // Not a `FileHandle`: it raises an exception, which nothing in Swift can
    // catch, for a file it cannot seek in or read, such as a pipe.
    let file = try MemoryMappedFile.openForReading(url: url)

    guard let magicRaw = try? file.read(offset: 0, as: UInt32.self),
          let magic = Magic(rawValue: magicRaw) else {
        throw MachOKitError.invalidMagic
    }

    if magic.isFat {
        return .fat(try FatFile(url: url))
    } else {
        return .machO(try MachOFile(url: url))
    }
}
