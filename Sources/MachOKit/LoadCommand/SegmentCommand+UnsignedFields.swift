import Foundation

// `virtualMemoryAddress`, `virtualMemorySize` and `Section.address` widen the
// load command's `UInt64` to `Int` with `numericCast`, which traps on a value
// above `Int.max`. A kernel's segments sit there (the x86_64 kernel's
// `__TEXT` at 0xffffff8000200000), so MachOKit's own reads take these
// unconverted values instead.

extension SegmentCommandProtocol {
    /// `vmaddr` as the load command stores it.
    var unsignedVirtualMemoryAddress: UInt64 {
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
    var unsignedVirtualMemorySize: UInt64 {
        switch self {
        case let segment as SegmentCommand64:
            segment.layout.vmsize
        case let segment as SegmentCommand:
            UInt64(segment.layout.vmsize)
        default:
            UInt64(bitPattern: Int64(virtualMemorySize))
        }
    }
}

extension SectionProtocol {
    /// `addr` as the section header stores it.
    var unsignedAddress: UInt64 {
        switch self {
        case let section as Section64:
            section.layout.addr
        case let section as Section:
            UInt64(section.layout.addr)
        default:
            UInt64(bitPattern: Int64(address))
        }
    }
}
