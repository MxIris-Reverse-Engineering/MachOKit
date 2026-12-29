//
//  MachOLoaded.swift
//  MachOKit
//
//

/// A Mach-O that is mapped into memory, as opposed to a ``MachOFile``, which is
/// read from a file.
///
/// This is the name to use in new code. "Image" on its own is the broader idea:
/// a main executable or a library is an image both in its file and once it has
/// been loaded. The name also goes with ``DyldCacheLoaded``, and with
/// `MachOLoaded` in dyld, which is a Mach-O mapped into memory too.
///
/// ``MachOImage`` is the same type and is not deprecated. A value made under
/// either name can be passed wherever the other is asked for, and an extension
/// of one is an extension of both.
///
/// ``` swift
/// let machO = MachOLoaded(name: "Foundation")!
/// ```
public typealias MachOLoaded = MachOImage
