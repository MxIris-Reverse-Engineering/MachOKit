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
        /// The number of bytes the commands take up, `sizeofcmds` of the
        /// header, or `nil` if it is not known.
        public let sizeOfCommands: Int?

        init(
            start: UnsafeRawPointer,
            numberOfCommands: Int,
            sizeOfCommands: Int? = nil
        ) {
            self.start = start
            self.numberOfCommands = numberOfCommands
            self.sizeOfCommands = sizeOfCommands
        }

        public func makeIterator() -> Iterator {
            Iterator(
                start: start,
                numberOfCommands: numberOfCommands,
                sizeOfCommands: sizeOfCommands
            )
        }
    }
}

extension MachOImage.LoadCommands {
    public struct Iterator: IteratorProtocol {
        public typealias Element = LoadCommand

        public let start: UnsafeRawPointer
        public let numberOfCommands: Int
        /// The number of bytes the commands take up, `sizeofcmds` of the
        /// header, or `nil` if it is not known.
        public let sizeOfCommands: Int?

        private var nextOffset: Int = 0
        private var nextIndex: Int = 0

        /// - Parameters:
        ///   - start: The first command.
        ///   - numberOfCommands: `ncmds` of the header.
        ///   - sizeOfCommands: `sizeofcmds` of the header. Without it, only
        ///     `numberOfCommands` bounds the walk, and a damaged list can lead
        ///     it into memory that holds no commands.
        public init(
            start: UnsafeRawPointer,
            numberOfCommands: Int,
            sizeOfCommands: Int? = nil
        ) {
            self.start = start
            self.numberOfCommands = numberOfCommands
            self.sizeOfCommands = sizeOfCommands
        }

        /// The next command MachOKit has a case for.
        ///
        /// A command with an unknown `cmd` is skipped, since its `cmdsize`
        /// still leads to the one behind it. The walk ends at a command that
        /// declares fewer bytes than its own header, or that does not fit in
        /// what is left of `sizeOfCommands`.
        public mutating func next() -> Element? {
            while nextIndex < numberOfCommands {
                let remainingSize = (sizeOfCommands ?? .max) - nextOffset
                guard remainingSize >= MemoryLayout<load_command>.size else {
                    return nil
                }

                let pointer = start.advanced(by: nextOffset)
                    .assumingMemoryBound(to: load_command.self)
                let commandSize = Int(pointer.pointee.cmdsize)
                guard commandSize >= MemoryLayout<load_command>.size,
                      commandSize <= remainingSize else {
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

extension MachOImage.LoadCommands {
    /// Filters by raw `cmd` so that other load commands are not decoded.
    public func _firstInfo<T: LoadCommandWrapper>(
        _ type: LoadCommandType,
        as _: T.Type,
        where predicate: (T) -> Bool
    ) -> T? {
        for info in infos(type, as: T.self) where predicate(info) {
            return info
        }
        return nil
    }
}
