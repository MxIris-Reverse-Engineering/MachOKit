//
//  LoadCommandWrapper.swift
//  
//
//  Created by p-x9 on 2023/11/29.
//  
//

import Foundation

public protocol LoadCommandWrapper: LayoutWrapper, Sendable where Layout: LoadCommandLayout {
    var offset: Int { get }

    /// Creates a command wrapper from its C layout.
    /// - Parameter offset: Byte offset from the start of the load-command region,
    ///   immediately after the Mach-O header.
    init(_ layout: Layout, offset: Int)

    mutating func swap()
}

extension LoadCommandWrapper {
    public mutating func swap() {
        Layout.swap(&layout)
    }
}

extension LoadCommandWrapper {
    /// How many of the `count` elements a command declares behind its layout
    /// lie within its `commandSize` bytes. A damaged count can exceed what is
    /// there; reading on would leave the command, and with it the file.
    func numberOfElements<Element>(
        declared count: UInt32,
        commandSize: UInt32,
        of _: Element.Type
    ) -> Int {
        let availableSize = max(0, Int(commandSize) - layoutSize)
        return min(Int(count), availableSize / MemoryLayout<Element>.size)
    }
}
