//
//  MachOFile+LoadCommands.swift
//
//
//  Created by p-x9 on 2023/12/04.
//  
//

import Foundation

extension MachOFile {
    public struct LoadCommands: Sequence, Sendable {
        public let data: Data
        public let numberOfCommands: Int
        public let isSwapped: Bool

        public func makeIterator() -> Iterator {
            Iterator(
                data: data,
                numberOfCommands: numberOfCommands,
                isSwapped: isSwapped
            )
        }
    }
}

extension MachOFile.LoadCommands {
    public struct Iterator: IteratorProtocol, Sendable {
        public typealias Element = LoadCommand

        public let data: Data
        public let numberOfCommands: Int
        public let isSwapped: Bool

        private var nextOffset: Int = 0
        private var nextIndex: Int = 0

        public init(
            data: Data,
            numberOfCommands: Int,
            isSwapped: Bool
        ) {
            self.data = data
            self.numberOfCommands = numberOfCommands
            self.isSwapped = isSwapped
        }

        /// The next command MachOKit has a case for.
        ///
        /// A command with an unknown `cmd` is skipped, since its `cmdsize`
        /// still leads to the one behind it. The walk ends at a command that
        /// declares fewer bytes than its own header, or that does not fit in
        /// what is left of `data`.
        public mutating func next() -> Element? {
            data.withUnsafeBytes { buffer in
                guard let baseAddress = buffer.baseAddress else { return nil }

                while nextIndex < numberOfCommands {
                    let remainingSize = buffer.count - nextOffset
                    guard remainingSize >= MemoryLayout<load_command>.size else {
                        return nil
                    }

                    let pointer = baseAddress.advanced(by: nextOffset)
                        .assumingMemoryBound(to: load_command.self)
                    let commandSize = Int(
                        isSwapped ? pointer.pointee.cmdsize.byteSwapped : pointer.pointee.cmdsize
                    )
                    guard commandSize >= MemoryLayout<load_command>.size,
                          commandSize <= remainingSize else {
                        return nil
                    }

                    let command = LoadCommand.convert(pointer, offset: nextOffset)

                    nextOffset += commandSize
                    nextIndex += 1

                    if let command {
                        return isSwapped ? command.swapped() : command
                    }
                }
                return nil
            }
        }
    }
}

extension MachOFile.LoadCommands: LoadCommandsProtocol {}

extension MachOFile.LoadCommands {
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
