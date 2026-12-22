//
//  MachOImage+LoadCommands.swift
//
//
//  Created by p-x9 on 2023/11/28.
//  
//

import Foundation

extension MachOImage {
    public struct LoadCommands: Sequence {
        public let start: UnsafeRawPointer
        public let numberOfCommands: Int

        public func makeIterator() -> Iterator {
            Iterator(
                start: start,
                numberOfCommands: numberOfCommands
            )
        }
    }
}

extension MachOImage.LoadCommands {
    public struct Iterator: IteratorProtocol {
        public typealias Element = LoadCommand

        public let start: UnsafeRawPointer
        public let numberOfCommands: Int

        private var nextOffset: Int = 0
        private var nextIndex: Int = 0

        public init(
            start: UnsafeRawPointer,
            numberOfCommands: Int
        ) {
            self.start = start
            self.numberOfCommands = numberOfCommands
        }

        /// The next command MachOKit has a case for.
        ///
        /// A command with an unknown `cmd` is skipped, since its `cmdsize`
        /// still leads to the one behind it. The walk ends at a command that
        /// declares fewer bytes than its own header.
        public mutating func next() -> Element? {
            while nextIndex < numberOfCommands {
                let pointer = start.advanced(by: nextOffset)
                    .assumingMemoryBound(to: load_command.self)
                let commandSize = Int(pointer.pointee.cmdsize)
                guard commandSize >= MemoryLayout<load_command>.size else {
                    return nil
                }

                let command = LoadCommand.convert(pointer, offset: nextOffset)

                nextOffset += commandSize
                nextIndex += 1

                if let command {
                    return command
                }
            }
            return nil
        }
    }
}

extension MachOImage.LoadCommands: LoadCommandsProtocol {}
