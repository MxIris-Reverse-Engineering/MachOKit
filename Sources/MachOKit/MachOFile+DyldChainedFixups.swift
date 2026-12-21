//
//  MachOFile+DyldChainedFixups.swift
//
//
//  Created by p-x9 on 2024/01/11.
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
import MachOKitC

extension MachOFile {
    public struct DyldChainedFixups {
        typealias FileSlice = File.FileSlice

        let fileSlice: FileSlice
        let isSwapped: Bool
    }
}

extension MachOFile.DyldChainedFixups: DyldChainedFixupsProtocol {
    public var header: DyldChainedFixupsHeader? {
        let ret = fileSlice.ptr
            .assumingMemoryBound(to: DyldChainedFixupsHeader.self)
            .pointee
        return isSwapped ? ret.swapped : ret
    }

    public var startsInImage: DyldChainedStartsInImage? {
        guard let header else { return nil }
        let offset: Int = numericCast(header.starts_offset)
        let ptr = fileSlice.ptr
            .advanced(by: offset)
        let layout = ptr
            .assumingMemoryBound(to: DyldChainedStartsInImage.Layout.self)
            .pointee
        let ret: DyldChainedStartsInImage = .init(
            layout: layout,
            offset: offset
        )
        return isSwapped ? ret.swapped : ret
    }

    public func startsInSegments(
        of startsInImage: DyldChainedStartsInImage?
    ) -> [DyldChainedStartsInSegment] {
        guard let startsInImage else { return [] }
        let offsets: [Int] = {
            let ptr = fileSlice.ptr
                .advanced(by: startsInImage.offset)
                .advanced(by: DyldChainedStartsInImage.layoutOffset(of: \.seg_info_offset))
            return UnsafeBufferPointer(
                start: ptr.assumingMemoryBound(to: UInt32.self),
                count: numericCast(startsInImage.seg_count)
            )
            .map { isSwapped ? $0.byteSwapped : $0 }
            .map { numericCast($0) }
        }()

        let ptr = fileSlice.ptr
            .advanced(by: startsInImage.offset)
        return offsets.enumerated().map { index, offset in
            // A segment with no fixups has `seg_info_offset` 0 (dyld skips
            // it). Reading there would reinterpret the image-level header as
            // this segment's starts, with a garbage `page_count`.
            guard offset != 0 else {
                return .init(
                    layout: .init(),
                    offset: startsInImage.offset,
                    segmentIndex: index
                )
            }
            let layout = ptr.advanced(by: offset)
                .assumingMemoryBound(to: DyldChainedStartsInSegment.Layout.self)
                .pointee
            let offset: Int = startsInImage.offset + offset
            let ret: DyldChainedStartsInSegment = .init(
                layout: layout,
                offset: offset,
                segmentIndex: index
            )
            return isSwapped ? ret.swapped : ret
        }
    }

    // xcrun dyld_info -fixup_chains "Path to Binary"
    public func pages(
        of startsInSegment: DyldChainedStartsInSegment?
    ) -> [DyldChainedPage] {
        guard let startsInSegment else { return [] }

        let ptr = fileSlice.ptr
            .advanced(by: startsInSegment.offset)
            .advanced(by: startsInSegment.layoutOffset(of: \.page_start))
            .assumingMemoryBound(to: UInt16.self)
        return UnsafeBufferPointer(
            start: ptr,
            count: numericCast(
                startsInSegment.page_count
            )
        )
        .map {
            isSwapped ? $0.byteSwapped : $0
        }
        .enumerated().map { .init(offset: $1, index: $0) }
    }

    public var imports: [DyldChainedImport] {
        guard let header,
              let  importsFormat = header.importsFormat else {
            return []
        }
        let offset: Int = numericCast(header.imports_offset)
        let ptr = fileSlice.ptr
            .advanced(by: offset)
        let count: Int = numericCast(header.imports_count)

        switch importsFormat {
        case .general:
            return UnsafeBufferPointer(
                start: ptr
                    .assumingMemoryBound(to: DyldChainedImportGeneral.self),
                count: count
            )
            .map { isSwapped ? $0.swapped : $0 }
            .map { .general($0) }

        case .addend:
            return UnsafeBufferPointer(
                start: ptr
                    .assumingMemoryBound(to: DyldChainedImportAddend.self),
                count: count
            )
            .map { isSwapped ? $0.swapped : $0 }
            .map { .addend($0) }

        case .addend64:
            return UnsafeBufferPointer(
                start: ptr
                    .assumingMemoryBound(to: DyldChainedImportAddend64.self),
                count: count
            )
            .map { isSwapped ? $0.swapped : $0 }
            .map { .addend64($0) }
        }
    }

    public func symbolName(for nameOffset: Int) -> String? {
        guard let header else { return nil }
        let ptr = fileSlice.ptr
            .advanced(by: numericCast(header.symbols_offset))
            .advanced(by: nameOffset)
            .assumingMemoryBound(to: CChar.self)
        return String(cString: ptr)
    }
}

extension MachOFile.DyldChainedFixups {
    /// Reads the complete `page_start` table of `startsInSegment`, including
    /// any `DYLD_CHAINED_PTR_START_MULTI` overflow entries that follow the
    /// first `page_count` entries up to `startsInSegment.size`.
    private func pageStartTable(
        of startsInSegment: DyldChainedStartsInSegment
    ) -> [UInt16] {
        let tableOffsetInStruct = startsInSegment.layoutOffset(of: \.page_start)
        let tableStartInSlice = startsInSegment.offset + tableOffsetInStruct
        guard tableStartInSlice >= 0, tableStartInSlice <= fileSlice.size else {
            return []
        }
        let declaredBytes = Int(startsInSegment.size) - tableOffsetInStruct
        let availableBytes = fileSlice.size - tableStartInSlice
        let byteCount = min(max(declaredBytes, Int(startsInSegment.page_count) * MemoryLayout<UInt16>.size), availableBytes)
        let entryCount = max(0, byteCount / MemoryLayout<UInt16>.size)
        guard entryCount > 0 else { return [] }
        let pointer = fileSlice.ptr
            .advanced(by: tableStartInSlice)
            .assumingMemoryBound(to: UInt16.self)
        return UnsafeBufferPointer(start: pointer, count: entryCount).map {
            isSwapped ? $0.byteSwapped : $0
        }
    }

    /// Resolves the on-disk byte range (relative to `machO.headerStartOffset`)
    /// of the Mach-O segment that owns `startsInSegment`.
    ///
    /// `dyld_chained_starts_in_segment.segment_offset` is a VM offset relative
    /// to `__TEXT.vmaddr` (`seg.vmaddr - __TEXT.vmaddr`), not a file offset.
    /// Whenever a preceding segment carries a zero-fill BSS tail
    /// (`vmsize > filesize`), subsequent segments' `fileoff` diverges from
    /// `segment_offset` (e.g. `__HIBDATA` and `__BOOTDATA` after `__DATA` in
    /// standalone arm64e kernels). Indexing `machO`'s segments by
    /// `startsInSegment.segmentIndex` matches dyld's
    /// `ChainedFixups::forEachFixupChainStartLocation`.
    private func segmentFileRanges(
        in machO: MachOFile
    ) -> [(fileOffset: UInt64, fileSize: UInt64)] {
        if machO.is64Bit {
            machO.segments64.map { ($0.unsignedFileOffset, $0.unsignedFileSize) }
        } else {
            machO.segments32.map { ($0.unsignedFileOffset, $0.unsignedFileSize) }
        }
    }

    private func segmentFileRange(
        of startsInSegment: DyldChainedStartsInSegment,
        in machO: MachOFile
    ) -> (fileOffset: UInt64, fileSize: UInt64)? {
        let targetIndex = startsInSegment.segmentIndex
        guard targetIndex >= 0 else { return nil }
        if machO.is64Bit {
            for (index, segment) in machO.segments64.enumerated() where index == targetIndex {
                return (segment.unsignedFileOffset, segment.unsignedFileSize)
            }
        } else {
            for (index, segment) in machO.segments32.enumerated() where index == targetIndex {
                return (segment.unsignedFileOffset, segment.unsignedFileSize)
            }
        }
        return nil
    }

    // https://github.com/apple-oss-distributions/dyld/blob/d1a0f6869ece370913a3f749617e457f3b4cd7c4/common/MachOLoaded.cpp#L884
    // xcrun dyld_info -fixup_chain_details "Path to Binary"
    // xcrun dyld_info -fixups "Path to Binary"
    public func pointers(
        of startsInSegment: DyldChainedStartsInSegment,
        in machO: MachOFile
    ) -> [DyldChainedFixupPointer] {
        let pages = pages(of: startsInSegment)
        let pageStarts = pageStartTable(of: startsInSegment)
        guard pages.count > 0, startsInSegment.page_size > 0 else { return [] }

        guard let segmentRange = segmentFileRange(of: startsInSegment, in: machO),
              segmentRange.fileSize > 0,
              let segmentFileOffset = Int(exactly: segmentRange.fileOffset),
              case (let sliceStart, false) = machO.headerStartOffset.addingReportingOverflow(segmentFileOffset),
              sliceStart >= 0,
              sliceStart < machO.fileHandle.size else {
            return []
        }
        let pageSize: Int = numericCast(startsInSegment.page_size)
        let (requestedLength, lengthOverflow) = pages.count.multipliedReportingOverflow(by: pageSize)
        let availableInFile = machO.fileHandle.size - sliceStart
        let availableInSegment = Int(exactly: segmentRange.fileSize) ?? availableInFile
        let maximumReadableLength = min(availableInFile, availableInSegment)
        let sliceLength = lengthOverflow ? maximumReadableLength : min(requestedLength, maximumReadableLength)
        guard sliceLength > 0,
              let pagesFileSlice = try? machO.fileHandle.fileSlice(
                offset: sliceStart,
                length: sliceLength
              ) else {
            return []
        }

        var pointers: [DyldChainedFixupPointer] = []

        for (index, page) in pages.enumerated() {
            var offsetInPage = page.offset

            if page.isNone { continue }
            if page.isMulti {
                var overflowIndex = Int(offsetInPage & ~UInt16(DYLD_CHAINED_PTR_START_MULTI))
                var chainEnd = false
                while !chainEnd, overflowIndex < pageStarts.count {
                    let overflowEntry = pageStarts[overflowIndex]
                    chainEnd = overflowEntry & UInt16(DYLD_CHAINED_PTR_START_LAST) != 0
                    offsetInPage = overflowEntry & ~UInt16(DYLD_CHAINED_PTR_START_LAST)
                    let pageContentStart: Int = index * pageSize
                    let chainOffset = pageContentStart + numericCast(offsetInPage)
                    walkChain(
                        offset: chainOffset,
                        pointerOffsetBias: segmentFileOffset,
                        pagesFileSlice: pagesFileSlice,
                        of: startsInSegment,
                        pointers: &pointers
                    )
                    overflowIndex += 1
                }
            } else {
                let pageContentStart: Int = index * pageSize
                let chainOffset = pageContentStart + numericCast(offsetInPage)
                walkChain(
                    offset: chainOffset,
                    pointerOffsetBias: segmentFileOffset,
                    pagesFileSlice: pagesFileSlice,
                    of: startsInSegment,
                    pointers: &pointers
                )
            }
        }

        return pointers
    }

    /// Walks only the pages whose file offsets overlap `fileRange`, returning
    /// every chained fixup pointer whose file offset lies within `fileRange`.
    ///
    /// For large `MH_FILESET` kernelcaches whose outer fixup table holds over a
    /// million pointers, walking a single kext's data range avoids decoding the
    /// entire image.
    public func pointers(
        inFileRange fileRange: Range<UInt64>,
        in machO: MachOFile
    ) -> [DyldChainedFixupPointer] {
        guard !fileRange.isEmpty, let startsInImage else { return [] }
        let segmentRanges = segmentFileRanges(in: machO)
        var matchingPointers: [DyldChainedFixupPointer] = []

        for startsInSegment in startsInSegments(of: startsInImage) {
            let pageSize = Int(startsInSegment.page_size)
            let pageCount = Int(startsInSegment.page_count)
            guard pageSize > 0,
                  pageCount > 0,
                  let pointerFormat = startsInSegment.pointerFormat,
                  segmentRanges.indices.contains(startsInSegment.segmentIndex) else {
                continue
            }
            let segmentRange = segmentRanges[startsInSegment.segmentIndex]
            guard segmentRange.fileSize > 0 else {
                continue
            }

            let segmentFileOffset = segmentRange.fileOffset
            let (pagesByteCount, pagesByteOverflow) = UInt64(pageSize).multipliedReportingOverflow(by: UInt64(pageCount))
            let effectiveSegmentLength = pagesByteOverflow
                ? segmentRange.fileSize
                : min(pagesByteCount, segmentRange.fileSize)
            let (segmentEndOffset, segmentEndOverflow) = segmentFileOffset.addingReportingOverflow(effectiveSegmentLength)
            guard !segmentEndOverflow else { continue }

            let overlapStart = max(fileRange.lowerBound, segmentFileOffset)
            let overlapEnd = min(fileRange.upperBound, segmentEndOffset)
            guard overlapStart < overlapEnd else { continue }

            let firstPageIndex = Int((overlapStart - segmentFileOffset) / UInt64(pageSize))
            let lastPageIndex = Int((overlapEnd - 1 - segmentFileOffset) / UInt64(pageSize))
            let pages = pages(of: startsInSegment)
            let pageStarts = pageStartTable(of: startsInSegment)
            guard firstPageIndex >= 0, lastPageIndex < pages.count else { continue }

            let slicePageCount = lastPageIndex - firstPageIndex + 1
            let (firstPageByteOffset, firstPageOverflow) = UInt64(firstPageIndex).multipliedReportingOverflow(by: UInt64(pageSize))
            guard !firstPageOverflow else { continue }
            let (sliceBaseOffset, sliceBaseOverflow) = segmentFileOffset.addingReportingOverflow(firstPageByteOffset)
            guard !sliceBaseOverflow, let sliceBaseInt = Int(exactly: sliceBaseOffset) else { continue }
            let (sliceStart, sliceStartOverflow) = machO.headerStartOffset.addingReportingOverflow(sliceBaseInt)
            guard !sliceStartOverflow, sliceStart >= 0, sliceStart < machO.fileHandle.size else {
                continue
            }
            let availableInFile = machO.fileHandle.size - sliceStart
            let availableInSegment = Int(exactly: segmentEndOffset - sliceBaseOffset) ?? availableInFile
            let maximumReadableLength = min(availableInFile, availableInSegment)
            let (requestedSliceLength, sliceLengthOverflow) = slicePageCount.multipliedReportingOverflow(by: pageSize)
            let sliceLength = sliceLengthOverflow ? maximumReadableLength : min(requestedSliceLength, maximumReadableLength)
            guard sliceLength > 0,
                  let pagesFileSlice = try? machO.fileHandle.fileSlice(
                    offset: sliceStart,
                    length: sliceLength
                  ) else {
                continue
            }

            let pointerWidth = pointerFormat.is64Bit ? 8 : 4
            var pagePointers: [DyldChainedFixupPointer] = []
            for pageIndex in firstPageIndex ... lastPageIndex {
                let page = pages[pageIndex]
                if page.isNone { continue }
                let localPageStart = (pageIndex - firstPageIndex) * pageSize
                var offsetInPage = page.offset
                if page.isMulti {
                    var overflowIndex = Int(offsetInPage & ~UInt16(DYLD_CHAINED_PTR_START_MULTI))
                    var chainEnd = false
                    while !chainEnd, overflowIndex < pageStarts.count {
                        let overflowEntry = pageStarts[overflowIndex]
                        chainEnd = overflowEntry & UInt16(DYLD_CHAINED_PTR_START_LAST) != 0
                        offsetInPage = overflowEntry & ~UInt16(DYLD_CHAINED_PTR_START_LAST)
                        _ = DyldChainedFixupPointer.walkChain(
                            startOffset: localPageStart + Int(offsetInPage),
                            pointerOffsetBias: sliceBaseInt,
                            pointerFormat: pointerFormat,
                            pointers: &pagePointers
                        ) { offset in
                            guard offset >= 0, offset + pointerWidth <= pagesFileSlice.size else {
                                return nil
                            }
                            return _fixupInfo(
                                at: offset,
                                in: pagesFileSlice,
                                pointerFormat: pointerFormat
                            )
                        }
                        overflowIndex += 1
                    }
                } else {
                    _ = DyldChainedFixupPointer.walkChain(
                        startOffset: localPageStart + Int(offsetInPage),
                        pointerOffsetBias: sliceBaseInt,
                        pointerFormat: pointerFormat,
                        pointers: &pagePointers
                    ) { offset in
                        guard offset >= 0, offset + pointerWidth <= pagesFileSlice.size else {
                            return nil
                        }
                        return _fixupInfo(
                            at: offset,
                            in: pagesFileSlice,
                            pointerFormat: pointerFormat
                        )
                    }
                }
            }

            for pointer in pagePointers {
                guard pointer.offset >= 0 else { continue }
                let pointerFileOffset = UInt64(pointer.offset)
                if fileRange.contains(pointerFileOffset) {
                    matchingPointers.append(pointer)
                }
            }
        }

        return matchingPointers
    }

    private func walkChain(
        offset: Int,
        pointerOffsetBias: Int,
        pagesFileSlice: FileSlice,
        of startsInSegment: DyldChainedStartsInSegment,
        pointers: inout [DyldChainedFixupPointer]
    ) {
        guard let pointerFormat = startsInSegment.pointerFormat else {
            return
        }
        let pointerWidth = pointerFormat.is64Bit ? 8 : 4
        _ = DyldChainedFixupPointer.walkChain(
            startOffset: offset,
            pointerOffsetBias: pointerOffsetBias,
            pointerFormat: pointerFormat,
            pointers: &pointers
        ) { offset in
            guard offset >= 0, offset + pointerWidth <= pagesFileSlice.size else {
                return nil
            }
            return _fixupInfo(
                at: offset,
                in: pagesFileSlice,
                pointerFormat: pointerFormat
            )
        }
    }
}

extension MachOFile.DyldChainedFixups {
    public func pointer(for offset: UInt64, in machO: MachOFile) -> DyldChainedFixupPointer? {
        guard let startsInImage = startsInImage else { return nil }
        let segmentRanges = segmentFileRanges(in: machO)
        var matched: (startsInSegment: DyldChainedStartsInSegment, fileOffset: UInt64, effectiveLength: UInt64)?
        for candidate in startsInSegments(of: startsInImage) {
            guard candidate.page_size > 0,
                  candidate.page_count > 0,
                  segmentRanges.indices.contains(candidate.segmentIndex) else {
                continue
            }
            let segmentRange = segmentRanges[candidate.segmentIndex]
            guard segmentRange.fileSize > 0 else {
                continue
            }
            let (pagesByteCount, pagesByteOverflow) = UInt64(candidate.page_size)
                .multipliedReportingOverflow(by: UInt64(candidate.page_count))
            let effectiveLength = pagesByteOverflow
                ? segmentRange.fileSize
                : min(pagesByteCount, segmentRange.fileSize)
            if segmentRange.fileOffset <= offset && offset - segmentRange.fileOffset < effectiveLength {
                matched = (candidate, segmentRange.fileOffset, effectiveLength)
                break
            }
        }
        guard let matched else { return nil }

        let startsInSegment = matched.startsInSegment
        let pages = pages(of: startsInSegment)
        let pageStarts = pageStartTable(of: startsInSegment)
        let pageSize: Int = numericCast(startsInSegment.page_size)
        let pageIndex: Int = numericCast(
            (offset - matched.fileOffset) / UInt64(pageSize)
        )
        guard pageIndex >= 0, pageIndex < pages.count else { return nil }
        let page = pages[pageIndex]
        guard !page.isNone else { return nil }

        let (pageByteOffset, pageByteOverflow) = UInt64(pageIndex).multipliedReportingOverflow(by: UInt64(pageSize))
        guard !pageByteOverflow else { return nil }
        let (pageFileOffset, pageFileOverflow) = matched.fileOffset.addingReportingOverflow(pageByteOffset)
        guard !pageFileOverflow,
              let pageFileOffsetInt = Int(exactly: pageFileOffset),
              case (let sliceStart, false) = machO.headerStartOffset.addingReportingOverflow(pageFileOffsetInt),
              sliceStart >= 0,
              sliceStart < machO.fileHandle.size else {
            return nil
        }
        let remainingInSegment = matched.effectiveLength - pageByteOffset
        let availableInFile = machO.fileHandle.size - sliceStart
        let availableInSegment = Int(exactly: remainingInSegment) ?? availableInFile
        let sliceLength = min(pageSize, min(availableInFile, availableInSegment))
        guard sliceLength > 0,
              let pagesFileSlice = try? machO.fileHandle.fileSlice(
                offset: sliceStart,
                length: sliceLength
              ) else {
            return nil
        }

        var offsetInPage = page.offset
        if page.isMulti {
            var overflowIndex = Int(offsetInPage & ~UInt16(DYLD_CHAINED_PTR_START_MULTI))
            var chainEnd = false
            while !chainEnd, overflowIndex < pageStarts.count {
                let overflowEntry = pageStarts[overflowIndex]
                chainEnd = overflowEntry & UInt16(DYLD_CHAINED_PTR_START_LAST) != 0
                offsetInPage = overflowEntry & ~UInt16(DYLD_CHAINED_PTR_START_LAST)

                if let pointer = walkChainAndFindPointer(
                    for: offset,
                    chainOffset: numericCast(offsetInPage),
                    pointerOffsetBias: pageFileOffsetInt,
                    pagesFileSlice: pagesFileSlice,
                    of: startsInSegment
                ) {
                    return pointer
                }

                overflowIndex += 1
            }
        } else {
            return walkChainAndFindPointer(
                for: offset,
                chainOffset: numericCast(offsetInPage),
                pointerOffsetBias: pageFileOffsetInt,
                pagesFileSlice: pagesFileSlice,
                of: startsInSegment
            )
        }

        return nil
    }
    private func walkChainAndFindPointer(
        for targetOffset: UInt64,
        chainOffset: Int,
        pointerOffsetBias: Int,
        pagesFileSlice: FileSlice,
        of startsInSegment: DyldChainedStartsInSegment
    ) -> DyldChainedFixupPointer? {
        guard let pointerFormat = startsInSegment.pointerFormat else {
            return nil
        }
        let pointerWidth = pointerFormat.is64Bit ? 8 : 4
        var chainOffset = chainOffset

        let stride = pointerFormat.stride
        var stop = false
        var chainEnd = false

        while !stop && !chainEnd {
            guard chainOffset >= 0,
                  chainOffset + pointerWidth <= pagesFileSlice.size,
                  let fixupInfo = _fixupInfo(
                    at: chainOffset,
                    in: pagesFileSlice,
                    pointerFormat: pointerFormat
                  ) else {
                stop = true
                continue
            }

            let (pointerOffset, pointerOffsetOverflow) = pointerOffsetBias.addingReportingOverflow(chainOffset)
            guard !pointerOffsetOverflow, pointerOffset >= 0 else {
                return nil
            }

            if UInt64(pointerOffset) == targetOffset {
                return DyldChainedFixupPointer(
                    offset: pointerOffset,
                    fixupInfo: fixupInfo
                )
            }

            if fixupInfo.next == 0 {
                chainEnd = true
            } else {
                let (distance, distanceOverflow) = stride.multipliedReportingOverflow(by: fixupInfo.next)
                let (nextOffset, nextOffsetOverflow) = chainOffset.addingReportingOverflow(distance)
                guard !distanceOverflow, !nextOffsetOverflow, nextOffset > chainOffset else {
                    return nil
                }
                chainOffset = nextOffset
            }
        }

        return nil
    }
}

extension MachOFile.DyldChainedFixups {
    @inline(__always)
    private func _fixupInfo(
        at offset: Int,
        in pagesFileSlice: FileSlice,
        pointerFormat: DyldChainedFixupPointerFormat
    ) -> DyldChainedFixupPointerInfo? {
        if pointerFormat.is64Bit {
//            faster than below code
//            let rawValue = data.advanced(by: offset).withUnsafeBytes {
//                $0.load(as: UInt64.self)
//            }
            guard let rawValue: UInt64 = try? pagesFileSlice.read(
                offset: offset,
                as: UInt64.self
            ) else {
                return nil
            }
            return .init(rawValue: rawValue, pointerFormat: pointerFormat)
        } else {
            guard let rawValue: UInt32 = try? pagesFileSlice.read(
                offset: offset
            ) else {
                return nil
            }
            return .init(rawValue: rawValue, pointerFormat: pointerFormat)
        }
    }
}
