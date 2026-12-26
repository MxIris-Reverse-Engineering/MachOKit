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

extension FileIOError {
    /// Runs `body`, throwing what fails in the system as a `POSIXError`.
    ///
    /// FileIO is not visible to those who use MachOKit, so an error of its own
    /// type is one they cannot tell apart from any other.
    static func rethrowingSystemErrors<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let FileIOError.system(code) {
            guard let posixCode = POSIXErrorCode(rawValue: code) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            throw POSIXError(posixCode)
        }
    }
}

extension MemoryMappedFile {
    /// Opens the file at `url` for reading, with an error that names it when
    /// it is not there or may not be read: a `POSIXError` does not say which
    /// file it is about.
    static func openForReading(url: URL) throws -> MemoryMappedFile {
        do {
            return try FileIOError.rethrowingSystemErrors {
                try open(url: url, isWritable: false)
            }
        } catch let error as POSIXError {
            switch error.code {
            case .ENOENT: throw CocoaError.missingFile(at: url)
            case .EACCES, .EPERM: throw CocoaError.unreadableFile(at: url)
            default: throw error
            }
        }
    }
}
