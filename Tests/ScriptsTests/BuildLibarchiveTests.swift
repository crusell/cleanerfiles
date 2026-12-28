import Foundation
import Testing

struct Unit_Security_CommittedLibarchive {
    @Test func matchesItsRecordedHashesAndInputs() throws {
        let result = try run(repository.appending(path: "scripts/build-libarchive.sh"), ["--verify"])
        #expect(result.status == 0, "\(result.output)")
    }
}
