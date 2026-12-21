//
//  Section+Data.swift
//  MachOKit
//

import Foundation
internal import FileIO

extension SectionProtocol {
    /// Returns the file-backed contents of this section.
    ///
    /// Sections without file-backed storage, such as `S_ZEROFILL` sections,
    /// return `nil`.
    @_spi(Support)
    public func data(in machO: MachOFile) -> Data? {
        let address = unsignedAddress
        let sectionSize = unsignedSize
        let sectionOffset = unsignedOffset
        guard let byteCount = Int(exactly: sectionSize) else {
            return nil
        }
        let (addressEnd, addressOverflow) = address.addingReportingOverflow(sectionSize)
        guard !addressOverflow,
              machO.segments.contains(where: { segment in
                  guard let range = segment.fileBackedVirtualMemoryRange else {
                      return false
                  }
                  return range.lowerBound <= address && addressEnd <= range.upperBound
              }) else {
            return nil
        }

        let fileOffset: UInt64
        if machO.isLoadedFromDyldCache {
            guard let cache = machO.cache,
                  let located = try? cache.locateValue({ $0.fileOffset(of: address) }),
                  let resolvedOffset = Int(exactly: located.value) else {
                return nil
            }
            return try? located.cache.fileHandle.readData(offset: resolvedOffset, length: byteCount)
        } else {
            guard machO.headerStartOffset >= 0 else { return nil }
            let (resolvedOffset, overflow) = sectionOffset.addingReportingOverflow(
                UInt64(machO.headerStartOffset)
            )
            guard !overflow else { return nil }
            fileOffset = resolvedOffset
        }

        guard let resolvedOffset = Int(exactly: fileOffset) else { return nil }
        return try? machO.fileHandle.readData(offset: resolvedOffset, length: byteCount)
    }

    /// Returns the mapped in-memory contents of this section.
    @_spi(Support)
    public func data(in machO: MachOImage) -> Data? {
        let address = unsignedAddress
        let sectionSize = unsignedSize
        guard let byteCount = Int(exactly: sectionSize) else {
            return nil
        }
        let (addressEnd, addressOverflow) = address.addingReportingOverflow(sectionSize)
        guard !addressOverflow,
              machO.segments.contains(where: { segment in
                  guard let range = segment.virtualMemoryRange else {
                      return false
                  }
                  return range.lowerBound <= address && addressEnd <= range.upperBound
              }),
              let vmaddrSlide = machO.vmaddrSlide else {
            return nil
        }
        let runtimeAddress = address &+ UInt64(bitPattern: Int64(vmaddrSlide))
        guard let addressBits = UInt(exactly: runtimeAddress),
              let pointer = UnsafeRawPointer(bitPattern: addressBits) else {
            return nil
        }
        return Data(bytes: pointer, count: byteCount)
    }
}
