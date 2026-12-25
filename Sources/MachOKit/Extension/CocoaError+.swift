//
//  CocoaError+.swift
//  MachOKit
//

import Foundation

extension CocoaError {
    /// The error for a file that does not hold what its header says it does.
    static func corruptFile(at url: URL) -> CocoaError {
        CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
    }

    /// The error for a file that is not there.
    static func missingFile(at url: URL) -> CocoaError {
        CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
    }

    /// The error for a file the process may not read.
    static func unreadableFile(at url: URL) -> CocoaError {
        CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: url.path])
    }
}
