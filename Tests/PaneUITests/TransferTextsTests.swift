import EngineProtocol
import Foundation
import Testing
import VFS

@testable import PaneUI

/// The texts of failed transfers and of warnings (ui.md section 11.3).
@Suite struct Unit_App_TransferTexts {
    static let marker = "MARKER-from-a-server"

    static let shown: [VFSError] = {
        let path = VFSPath.root
        return [
            .notFound(path), .alreadyExists(path), .permissionDenied(path), .notADirectory(path), .isADirectory(path),
            .directoryNotEmpty(path), .insufficientSpace, .quotaExceeded, .nameInvalid("a:b"), .readOnly,
            .unsupported(operation: marker), .authenticationFailed(reason: marker), .hostKeyRejected,
            .certificateRejected(reason: marker), .connectionLost, .timedOut, .serverBusy(), .hostNotFound("web01"),
            .connectionRefused, .protocolViolation(detail: marker), .other(domain: "ftp", code: 550, message: marker),
        ]
    }()

    private func other(_ domain: String, _ code: Int) -> VFSError {
        .other(domain: domain, code: code, message: Self.marker)
    }

    private var general: String? { other("ftp", 550).transferReason }

    @Test(arguments: shown) func everyCaseHasAText(_ error: VFSError) throws {
        let reason = try #require(error.transferReason)
        #expect(!reason.isEmpty)
        #expect(!reason.hasPrefix("transfer."))
        #expect(!error.technicalDetail.isEmpty)
    }

    @Test func cancelledIsNotShown() {
        #expect(VFSError.cancelled.transferReason == nil)
    }

    @Test func theErrorsOfTheEngineHaveTextsOfTheirOwn() {
        let texts = (1...12).compactMap { other("TransferEngine", $0).transferReason }
        #expect(texts.count == 12)
        #expect(Set(texts).count == 12)
        #expect(!texts.contains(general ?? ""))
    }

    @Test func otherKnownCodesHaveTextsOfTheirOwn() {
        let errors = [
            other("VFS", 1), other("EngineService", 1), other("EngineService", 2), other("EngineService", 3),
            other("POSIX", Int(EBUSY)),
        ]
        let texts = errors.compactMap(\.transferReason)
        #expect(Set(texts).count == 5)
        #expect(!texts.contains(general ?? ""))
    }

    @Test func anUnknownCodeAndABadReplyGetTheGeneralText() {
        #expect(other("TransferEngine", 99).transferReason == general)
        #expect(VFSError.protocolViolation(detail: Self.marker).transferReason == general)
    }

    @Test func theHostNameIsShown() {
        #expect(VFSError.hostNotFound("web01").transferReason?.contains("web01") == true)
    }

    @Test(arguments: shown) func noTextFromAServerIsShown(_ error: VFSError) {
        #expect(error.transferReason?.contains(Self.marker) == false)
        #expect(!error.technicalDetail.contains(Self.marker))
    }

    @Test func theDetailNamesTheCase() {
        #expect(VFSError.notFound(.root).technicalDetail == "notFound")
        #expect(other("POSIX", 16).technicalDetail == "other POSIX 16")
    }

    @Test func everySkipReasonOfASyncHasAText() {
        let texts = SkipReason.allCases.compactMap { TransferWarningText.text(for: $0.rawValue) }
        #expect(texts.count == SkipReason.allCases.count)
        #expect(Set(texts).count == texts.count)
        #expect(!texts.contains { $0.isEmpty || $0.hasPrefix("transfer.") })
    }

    @Test func everyKnownWarningHasAText() {
        let codes = [
            "sourceNotRemoved", "replacedFileNotRemoved", "dateUnclear", "sameFile", "symlinkSkipped",
            "attributesDropped", "keptTemporaryName",
        ]
        let texts = codes.compactMap { TransferWarningText.text(for: $0) }
        #expect(texts.count == codes.count)
        #expect(Set(texts).count == codes.count)
        #expect(!texts.contains { $0.isEmpty || $0.hasPrefix("transfer.") })
        #expect(TransferWarningText.text(for: "fromALaterVersion") == nil)
    }
}
