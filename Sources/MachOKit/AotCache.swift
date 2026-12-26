//
//  AotCache.swift
//  MachOKit
//
//  Created by p-x9 on 2025/01/29
//  
//

import Foundation
#if compiler(>=6.0) || (compiler(>=5.10) && hasFeature(AccessLevelOnImport))
internal import FileIO
internal import FileIOBinary
#else
@_implementationOnly import FileIO
@_implementationOnly import FileIOBinary
#endif

public struct AotCache {
    typealias File = MemoryMappedFile

    /// URL of loaded dyld cache file
    public let url: URL
    let fileHandle: File
    let _fileHandleIdentity: FileHandleIdentityBox

//    public var headerSize: Int {
//        header.headerSize
//    }

    /// Header for dyld cache
    public let header: AotCacheHeader

    public init(url: URL) throws {
        self.url = url
        let fileHandle = try FileIOError.rethrowingSystemErrors {
            try File.open(url: url, isWritable: false)
        }
        fileHandle.closeDescriptorAfterMapping()
        self.fileHandle = fileHandle
        self._fileHandleIdentity = FileHandleIdentityStore.identity(
            for: fileHandle
        )

        // read header
        guard fileHandle.size >= AotCacheHeader.layoutSize else {
            throw CocoaError.corruptFile(at: url)
        }
        self.header = try fileHandle.read(offset: 0)

        // check magic of header
        guard header.magic == "AotCache" else {
            throw MachOKitError.invalidMagic
        }

        // A file cut off by an interrupted copy: the mappings, and the code
        // fragments the first of them covers, are read without asking.
        let mappingInfosSize = AotCache.numberOfMappingInfos * DyldCacheMappingInfo.layoutSize
        guard fileHandle.size >= AotCacheHeader.layoutSize + mappingInfosSize,
              mappingInfos[0].size <= UInt64(fileHandle.size) else {
            throw CocoaError.corruptFile(at: url)
        }
    }
}

extension AotCache {
    public var codeSign: MachOFile.CodeSign? {
        // The last thing in the file, and the one thing a cache opens without.
        guard let offset = Int(exactly: header.code_signature_offset),
              let length = Int(exactly: header.code_signature_size),
              let fileSlice = try? fileHandle.fileSlice(offset: offset, length: length) else {
            return nil
        }
        return .init(fileSlice: fileSlice)
    }
}

extension AotCache {
    private static let numberOfMappingInfos = 3

    /// Sequence of mapping infos
    public var mappingInfos: DataSequence<DyldCacheMappingInfo> {
        fileHandle.readDataSequence(
            offset: numericCast(header.layoutSize),
            numberOfElements: AotCache.numberOfMappingInfos
        )
    }
}

extension AotCache {
    /// Sequence of code fragments
    public var codeFragments: CodeFragments {
        let mapping = mappingInfos[0]

        let offset = header.headerSize
        let size = numericCast(mapping.size) - offset

        let fileSlice = try! fileHandle.fileSlice(
            offset: offset,
            length: numericCast(mapping.size) - offset
        )
        return .init(
            fileSlice: fileSlice,
            offset: offset,
            size: size,
            numberOfEntries: numericCast(header.num_code_fragments)
        )
    }
}
