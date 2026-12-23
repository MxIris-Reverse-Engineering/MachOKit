//
//  MemoryMappedFile+Descriptor.swift
//  MachOKit
//

import Foundation
#if compiler(>=6.0) || (compiler(>=5.10) && hasFeature(AccessLevelOnImport))
@_spi(Core) internal import FileIO
#else
@_spi(Core) @_implementationOnly import FileIO
#endif

extension MemoryMappedFile {
    /// Closes the descriptor a read-only file was mapped through.
    ///
    /// A mapping outlives the descriptor it was made with, and the file keeps
    /// it only to resize a writable one, so a file opened for reading needs it
    /// no longer. Kept, it was one descriptor per opened file for as long as
    /// the file lived: the host's dyld cache alone is 82 of them on macOS 27,
    /// of the 256 an application may have open by default.
    ///
    /// Call it once, before the file is shared: nothing guards the
    /// descriptor against a second thread.
    func closeDescriptorAfterMapping() {
        guard !isWritable, fileDescriptor >= 0 else { return }
        close(fileDescriptor)
        // What `MemoryMappedFile` calls a file without a descriptor; its
        // `deinit` then has none to close.
        fileDescriptor = -1
    }
}

extension ConcatenatedMemoryMappedFile {
    /// ``MemoryMappedFile/closeDescriptorAfterMapping()`` for every file of
    /// the concatenation.
    func closeDescriptorsAfterMapping() {
        for segment in _files {
            segment._file.closeDescriptorAfterMapping()
        }
    }
}
