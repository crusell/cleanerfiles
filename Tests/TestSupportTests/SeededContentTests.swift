import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_SeededContent {
    private let block: UInt64 = 64 * 1024

    @Test(arguments: [1, 7, 8, 9, 4096, 65_535, 65_536, 65_537])
    func anySplitGivesTheSameBytes(chunk: Int) {
        let content = SeededContent(seed: 42)
        let start = block - 5
        let total = 3 * Int(block) + 11
        let whole = content.bytes(at: start, count: total)
        var joined = Data()
        while joined.count < total {
            joined += content.bytes(at: start + UInt64(joined.count), count: min(chunk, total - joined.count))
        }
        #expect(whole.count == total)
        #expect(joined == whole)
    }

    @Test func sameSeedGivesTheSameBytesAndOtherSeedsDoNot() {
        let bytes = SeededContent(seed: 1).bytes(at: 100, count: 1000)
        #expect(SeededContent(seed: 1).bytes(at: 100, count: 1000) == bytes)
        #expect(SeededContent(seed: 2).bytes(at: 100, count: 1000) != bytes)
    }

    @Test func blocksDiffer() {
        let content = SeededContent(seed: 3)
        let blocks = (0..<8).map { content.bytes(at: UInt64($0) * block, count: Int(block)) }
        #expect(Set(blocks).count == blocks.count)
    }

    @Test func offsetsAboveFourGiB() {
        let content = SeededContent(seed: 4)
        let offset: UInt64 = 5 << 30
        let bytes = content.bytes(at: offset - 3, count: 20)
        #expect(bytes.count == 20)
        #expect(Data(bytes.dropFirst(3)) == content.bytes(at: offset, count: 17))
        #expect(content.bytes(at: offset, count: 17) != content.bytes(at: offset - (4 << 30), count: 17))
    }

    @Test func emptyCount() {
        #expect(SeededContent(seed: 5).bytes(at: 9, count: 0).isEmpty)
    }

    /// The reference output of SplitMix64 for seed 0.
    @Test func generatorIsSplitMix64() {
        var generator = SeededGenerator(seed: 0)
        #expect(generator.next() == 0xE220_A839_7B1D_CDAF)
        #expect(generator.next() == 0x6E78_9E6A_A1B9_65F4)
    }
}
