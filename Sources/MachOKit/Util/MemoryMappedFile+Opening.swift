//
//  MemoryMappedFile+Opening.swift
//  MachOKit
//

import Foundation
#if compiler(>=6.0) || (compiler(>=5.10) && hasFeature(AccessLevelOnImport))
internal import FileIO
#else
@_implementationOnly import FileIO
#endif

extension MemoryMappedFile {
    /// Opens the file at `url` for reading, with an error that names it when
    /// it is not there or may not be read: `open(url:isWritable:)` throws a
    /// `POSIXError`, which does not say which file it is about.
    static func openForReading(url: URL) throws -> MemoryMappedFile {
        do {
            return try open(url: url, isWritable: false)
        } catch let error as POSIXError {
            switch error.code {
            case .ENOENT: throw CocoaError.missingFile(at: url)
            case .EACCES, .EPERM: throw CocoaError.unreadableFile(at: url)
            default: throw error
            }
        }
    }
}
