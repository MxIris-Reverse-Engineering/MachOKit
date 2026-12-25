import Foundation

// `virtualMemoryAddress`, `virtualMemorySize` and `Section.address` widen the
// load command's `UInt64` to `Int` with `numericCast`, which traps on a value
// above `Int.max`. A kernel's segments sit there (the x86_64 kernel's
// `__TEXT` at 0xffffff8000200000), so MachOKit's own reads take these
// unconverted values instead.

extension SegmentCommandProtocol {
    /// `vmaddr` as the load command stores it.
    public var unsignedVirtualMemoryAddress: UInt64 {
        switch self {
        case let segment as SegmentCommand64:
            segment.layout.vmaddr
        case let segment as SegmentCommand:
            UInt64(segment.layout.vmaddr)
        default:
            UInt64(bitPattern: Int64(virtualMemoryAddress))
        }
    }

    /// `vmsize` as the load command stores it.
    public var unsignedVirtualMemorySize: UInt64 {
        switch self {
        case let segment as SegmentCommand64:
            segment.layout.vmsize
        case let segment as SegmentCommand:
            UInt64(segment.layout.vmsize)
        default:
            UInt64(bitPattern: Int64(virtualMemorySize))
        }
    }

    /// `fileoff` as the load command stores it.
    public var unsignedFileOffset: UInt64 {
        switch self {
        case let segment as SegmentCommand64:
            segment.layout.fileoff
        case let segment as SegmentCommand:
            UInt64(segment.layout.fileoff)
        default:
            UInt64(bitPattern: Int64(fileOffset))
        }
    }

    /// `filesize` as the load command stores it.
    public var unsignedFileSize: UInt64 {
        switch self {
        case let segment as SegmentCommand64:
            segment.layout.filesize
        case let segment as SegmentCommand:
            UInt64(segment.layout.filesize)
        default:
            UInt64(bitPattern: Int64(fileSize))
        }
    }
}

extension SectionProtocol {
    /// `addr` as the section header stores it.
    public var unsignedAddress: UInt64 {
        switch self {
        case let section as Section64:
            section.layout.addr
        case let section as Section:
            UInt64(section.layout.addr)
        default:
            UInt64(bitPattern: Int64(address))
        }
    }

    /// `size` as the section header stores it.
    public var unsignedSize: UInt64 {
        switch self {
        case let section as Section64:
            section.layout.size
        case let section as Section:
            UInt64(section.layout.size)
        default:
            UInt64(bitPattern: Int64(size))
        }
    }

    /// `offset` as the section header stores it.
    public var unsignedOffset: UInt64 {
        switch self {
        case let section as Section64:
            UInt64(section.layout.offset)
        case let section as Section:
            UInt64(section.layout.offset)
        default:
            UInt64(bitPattern: Int64(offset))
        }
    }
}
