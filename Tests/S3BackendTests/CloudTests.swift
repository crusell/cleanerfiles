import Foundation
import TestSupport
import Testing

@testable import S3Backend

/// Against the test bucket at AWS (testing.md tier L9). Skipped without its four variables. With `AWS_SESSION_TOKEN` the
/// requests carry that token too.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled("no AWS test bucket") { awsBucket != nil })
struct Cloud_S3_Signing {
    @Test func files() async throws { try await store().withFolder(useFiles) }
    @Test func storedBytes() async throws { try await store().withFolder(useCodedObject) }
    @Test func removalOfMany() async throws { try await store().withFolder(useRemovalOfMany) }
    @Test func uploadInParts() async throws {
        try await store().withFolder(sizes: PartSizes(part: 5 << 20), useUploadInParts)
    }
    @Test func resume() async throws { try await store().withFolder(sizes: PartSizes(part: 5 << 20), useResume) }
    @Test func copyInRanges() async throws {
        try await store().withFolder(sizes: PartSizes(oneCopy: 6 << 20, copyPart: 5 << 20), useCopyInRanges)
    }

    /// The endpoint and the signature start with that region, and the answer of the store corrects both.
    @Test func aWrongRegionIsCorrected() async throws {
        try await store(region: otherRegion()).withFolder(useFiles)
    }

    @Test(.enabled("nothing to record to") { CloudRecording.directory != nil }) func recording() async throws {
        let store = try store()
        let directory = try #require(CloudRecording.directory).appending(path: "aws")
        try await store.withFolder { _, folder in
            try await CloudRecorder(store, folder, to: directory).record(wrongRegion: otherRegion())
        }
    }

    private func store(region: String? = nil) throws -> CloudStore {
        try .aws(try #require(awsBucket), region: region)
    }

    private func otherRegion() throws -> String {
        try #require(awsBucket).region == "us-east-1" ? "eu-west-1" : "us-east-1"
    }
}

/// Against the test bucket at Backblaze B2 (testing.md tier L9). Skipped without its four variables. There is no test of
/// a wrong region: each region has its own host, which knows nothing of the buckets of the others.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled("no B2 test bucket") { b2Bucket != nil })
struct Cloud_S3_Backblaze {
    @Test func files() async throws { try await store().withFolder(useFiles) }
    @Test func storedBytes() async throws { try await store().withFolder(useCodedObject) }
    @Test func removalOfMany() async throws { try await store().withFolder(useRemovalOfMany) }
    @Test func uploadInParts() async throws {
        try await store().withFolder(sizes: PartSizes(part: 5 << 20), useUploadInParts)
    }
    @Test func resume() async throws { try await store().withFolder(sizes: PartSizes(part: 5 << 20), useResume) }
    @Test func copyInRanges() async throws {
        try await store().withFolder(sizes: PartSizes(oneCopy: 6 << 20, copyPart: 5 << 20), useCopyInRanges)
    }

    @Test(.enabled("nothing to record to") { CloudRecording.directory != nil }) func recording() async throws {
        let store = try store()
        let directory = try #require(CloudRecording.directory).appending(path: "b2")
        try await store.withFolder { _, folder in
            try await CloudRecorder(store, folder, to: directory).record()
        }
    }

    private func store() throws -> CloudStore { try .backblaze(try #require(b2Bucket)) }
}

private var awsBucket: CloudBucket? { .aws(in: ProcessInfo.processInfo.environment) }
private var b2Bucket: CloudBucket? { .b2(in: ProcessInfo.processInfo.environment) }

/// The tests of the cloud suites against the local servers, so that those suites need never be aimed at another store.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct Integration_S3_CloudBodies {
    @Test(.requires(.s3Main)) func onSeaweedFS() async throws { try await run(.s3Main, keepsVersions: true) }
    /// Garage has no versions.
    @Test(.requires(.s3Second)) func onGarage() async throws { try await run(.s3Second, keepsVersions: false) }

    private func run(_ server: TestServer, keepsVersions: Bool) async throws {
        let store = try CloudStore.local(server, keepsVersions: keepsVersions)
        try await store.withFolder(useFiles)
        try await store.withFolder(useCodedObject)
        try await store.withFolder(useRemovalOfMany)
        try await store.withFolder(sizes: PartSizes(part: 5 << 20), useUploadInParts)
        try await store.withFolder(sizes: PartSizes(part: 5 << 20), useResume)
        try await store.withFolder(sizes: PartSizes(oneCopy: 6 << 20, copyPart: 5 << 20), useCopyInRanges)

        let scratch = URL.temporaryDirectory.appending(path: "cfm-recordings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let directory = (CloudRecording.directory ?? scratch).appending(path: server.key)
        // The recorder does not correct a region.
        var signed = store
        if server.key == TestServer.s3Second.key { signed.configuration.region = "garage" }
        try await signed.withFolder { [signed] _, folder in
            try await CloudRecorder(signed, folder, to: directory).record(wrongRegion: "us-west-2")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).count >= 13)
    }
}

struct Unit_S3_CloudBuckets {
    private static let aws = [
        "CFM_TEST_AWS_BUCKET": "bucket", "CFM_TEST_AWS_REGION": "eu-north-1", "AWS_ACCESS_KEY_ID": "id",
        "AWS_SECRET_ACCESS_KEY": "secret",
    ]
    private static let b2 = [
        "CFM_TEST_B2_BUCKET": "bucket", "CFM_TEST_B2_REGION": "eu-central-003", "CFM_TEST_B2_KEY_ID": "id",
        "CFM_TEST_B2_APPLICATION_KEY": "secret",
    ]

    @Test func eachProviderHasItsOwnEndpoint() throws {
        let aws = try CloudStore.aws(try #require(.aws(in: Self.aws)))
        #expect(aws.configuration.endpoint.absoluteString == "https://s3.eu-north-1.amazonaws.com")
        #expect(aws.configuration.region == "eu-north-1" && !aws.configuration.usesPathStyle)
        let b2 = try CloudStore.backblaze(try #require(.b2(in: Self.b2)))
        #expect(b2.configuration.endpoint.absoluteString == "https://s3.eu-central-003.backblazeb2.com")
        #expect(b2.configuration.region == "eu-central-003" && b2.configuration.usesPathStyle)
        #expect(!aws.configuration.usesSessionToken && !b2.configuration.usesSessionToken)
    }

    @Test(arguments: aws.keys.sorted(), ["", nil])
    func awsNeedsAllItsVariables(name: String, value: String?) {
        var environment = Self.aws.merging(Self.b2) { first, _ in first }
        environment[name] = value
        let isMissing = CloudBucket.aws(in: environment) == nil
        #expect(isMissing)
        let hasOther = CloudBucket.b2(in: environment) != nil
        #expect(hasOther)
    }

    @Test(arguments: b2.keys.sorted(), ["", nil])
    func backblazeNeedsAllItsVariables(name: String, value: String?) {
        var environment = Self.aws.merging(Self.b2) { first, _ in first }
        environment[name] = value
        let isMissing = CloudBucket.b2(in: environment) == nil
        #expect(isMissing)
        let hasOther = CloudBucket.aws(in: environment) != nil
        #expect(hasOther)
    }

    @Test func onlyAWSTakesTheSessionToken() throws {
        let token = ["AWS_SESSION_TOKEN": "token"]
        let aws = try CloudStore.aws(try #require(.aws(in: Self.aws.merging(token) { $1 })))
        #expect(aws.configuration.usesSessionToken)
        let b2 = try CloudStore.backblaze(try #require(.b2(in: Self.b2.merging(token) { $1 })))
        #expect(!b2.configuration.usesSessionToken)
    }

    // MARK: - A bucket that is used for something else

    @Test(
        arguments: [
            (["photo.jpg"], nil, true), (["cfm-cloud-1/a"], ["photo.jpg"], true), (["cfm-cloud-1/a"], [], false),
            ([], nil, false),
        ] as [([String], [String]?, Bool)])
    func otherObjectsAreFound(first: [String], after: [String]?, isOther: Bool) async throws {
        var exchanges = [Exchange("GET /bucket?list-type=2&max-keys=1", reply(listing(first)))]
        if let after {
            exchanges.append(
                Exchange("GET /bucket?list-type=2&max-keys=1&start-after=cfm-cloud-~", reply(listing(after))))
        }
        try await play(exchanges) { files async throws in
            #expect(try await holdsOtherObjects(files.client, bucket: "bucket") == isOther)
        }
    }

    // MARK: - Recording

    @Test func aRecordingHasNothingOfTheAccount() throws {
        let document = """
            <Error xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><AWSAccessKeyId>KEYID</AWSAccessKeyId>\
            <StringToSign>AWS4-HMAC-SHA256
            20261230T000000Z</StringToSign><SignatureProvided>abc</SignatureProvided>\
            <CanonicalRequest>GET
            host:mine.s3.amazonaws.com</CanonicalRequest><RequestId>R</RequestId><HostId>H</HostId>\
            <Owner><ID>0123456789012</ID><DisplayName>name</DisplayName></Owner><UploadId>U</UploadId>\
            <Message>User: arn:aws:iam::123456789012:user/me may not</Message><Key>mine/å</Key>\
            <Location>https://mine.s3.eu-north-1.amazonaws.com/a%2Fb</Location>\
            <Endpoint>mine.s3.amazonaws.com</Endpoint></Error>
            """
        let expected = """
            <Error xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><AWSAccessKeyId>REDACTED</AWSAccessKeyId>\
            <StringToSign>REDACTED</StringToSign><SignatureProvided>REDACTED</SignatureProvided>\
            <CanonicalRequest>REDACTED</CanonicalRequest><RequestId>REDACTED</RequestId><HostId>REDACTED</HostId>\
            <Owner><ID>REDACTED</ID><DisplayName>REDACTED</DisplayName></Owner><UploadId>REDACTED</UploadId>\
            <Message>User: REDACTED may not</Message><Key>examplebucket/å</Key>\
            <Location>https://s3.example/a%2Fb</Location><Endpoint>s3.example</Endpoint></Error>
            """
        let text = try CloudRecording.redacted(document, name: "any", bucket: "mine", secrets: ["KEYID", "SECRET"])
        #expect(text == expected)
    }

    @Test func anUnknownElementIsRedacted() throws {
        let document = "<New a=\"b\">c0ffee</New><Keys><Key>a</Key></Keys><Token-0>t</Token-0><Empty></Empty>"
        let text = try CloudRecording.redacted(document, name: "any", bucket: "mine", secrets: [])
        #expect(
            text == "<New a=\"b\">REDACTED</New><Keys><Key>a</Key></Keys><Token-0>REDACTED</Token-0><Empty></Empty>")
    }

    /// The end of a UUID can look like the number of an account.
    @Test func theFolderOfTheTestsIsNoAccount() throws {
        let document = "<Key>cfm-cloud-313DA1DA-AD32-42DC-9781-123456789012/a</Key>"
        #expect(try CloudRecording.redacted(document, name: "any", bucket: "mine", secrets: []) == document)
    }

    /// As a failed expectation prints them.
    @Test func theKeyIDIsNotPrinted() throws {
        let store = try CloudStore.aws(try #require(.aws(in: Self.aws.merging(["AWS_ACCESS_KEY_ID": "KEYID"]) { $1 })))
        let files = S3FileSystem(id: .connection(UUID()), client: client(store.configuration, secret: "secret"))
        defer { files.disconnect() }
        var printed = ""
        dump(files, to: &printed)
        let isHidden = !printed.contains("KEYID")
        #expect(isHidden)
    }

    @Test(arguments: ["<Message>KEYID</Message>", "<Key>xSECRETx</Key>", "<Message>123456789012</Message>"])
    func aRecordingThatStillHoldsASecretIsRefused(document: String) {
        #expect(throws: CloudRecording.Refused(name: "any")) {
            try CloudRecording.redacted(document, name: "any", bucket: "mine", secrets: ["KEYID", "SECRET"])
        }
    }
}
