import Foundation
import Synchronization

/// SplitMix64: the same seed gives the same numbers on every platform.
package struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    package init(seed: UInt64) {
        state = seed
    }

    package mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Endless pseudo-random file content that depends only on the seed and the offset.
///
/// One 64 KiB block repeats, with the block's index in its first 8 bytes so that no two blocks are equal.
/// The bytes are copied in bulk, so that large files stay fast in a debug build.
package struct SeededContent: Sendable {
    private static let blockSize = 64 * 1024
    private let block: Block

    /// The block, generated only as far as it has been asked for, because most files of a test are small.
    private final class Block: Sendable {
        private let state: Mutex<(generator: SeededGenerator, bytes: [UInt8])>

        init(seed: UInt64) {
            state = Mutex((generator: SeededGenerator(seed: seed), bytes: []))
        }

        /// At least the first `count` bytes.
        func prefix(_ count: Int) -> [UInt8] {
            state.withLock { state in
                while state.bytes.count < count {
                    let next = state.generator.next().littleEndian
                    withUnsafeBytes(of: next) { state.bytes.append(contentsOf: $0) }
                }
                return state.bytes
            }
        }
    }

    package init(seed: UInt64) {
        block = Block(seed: seed)
    }

    package func bytes(at offset: UInt64, count: Int) -> Data {
        let first = Int(offset % UInt64(Self.blockSize))
        let block = self.block.prefix(min(first + count, Self.blockSize))
        var result = Data(count: count)
        result.withUnsafeMutableBytes { output in
            block.withUnsafeBytes { block in
                var done = 0
                while done < count {
                    let position = offset + UInt64(done)
                    let start = Int(position % UInt64(Self.blockSize))
                    let length = min(Self.blockSize - start, count - done)
                    UnsafeMutableRawBufferPointer(rebasing: output[done..<done + length]).copyMemory(
                        from: UnsafeRawBufferPointer(rebasing: block[start..<start + length]))
                    if start < 8 {
                        withUnsafeBytes(of: (position / UInt64(Self.blockSize)).littleEndian) { index in
                            let stamped = min(8 - start, length)
                            UnsafeMutableRawBufferPointer(rebasing: output[done..<done + stamped]).copyMemory(
                                from: UnsafeRawBufferPointer(rebasing: index[start..<start + stamped]))
                        }
                    }
                    done += length
                }
            }
        }
        return result
    }
}
