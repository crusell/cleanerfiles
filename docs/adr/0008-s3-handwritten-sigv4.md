# 0008: Hand-written S3 client on URLSession

## Status

Accepted, 2026-12-28, pending spike S10 (signer against SeaweedFS, Cloudflare R2, Backblaze B2 and AWS, and multipart resume).

## Context

The product supports Amazon S3 and compatible object stores.

A file manager needs a small part of the S3 API: listing buckets and objects, reading with byte ranges, writing (including large objects in parts), copying on the server, and deleting.
Requests must be signed with AWS Signature Version 4 (SigV4), a scheme in which the client hashes a canonical form of the request and signs it with a key derived from the secret key, the date, the region and the service name.

Compatible stores differ from AWS in details that matter.
Cloudflare R2 rejects ACL headers and many `x-amz-*` extras.
Backblaze B2 does not support object-level ACLs.
Custom hosts usually need path-style addressing (the bucket in the URL path) instead of virtual-hosted addressing (the bucket in the host name).
Newer AWS SDKs send CRC integrity checksums by default, which broke several compatible stores in 2025; this last point comes from prior knowledge in the research note and is **unverified**.

The engine already has `HTTPTransport`, a thin wrapper over `URLSession` ([architecture.md](../architecture.md) section 3).
`URLSession` brings the system's proxy, VPN and trust behaviour at no cost.

## Decision

1. `S3Backend` is hand-written on `HTTPTransport`, with our own SigV4 signer using CryptoKit (swift-crypto on Linux).
2. It implements about 16 operations: ListBuckets, ListObjectsV2 with a delimiter, HeadObject, GetObject with `Range`, PutObject, the multipart set (CreateMultipartUpload, UploadPart, CompleteMultipartUpload, AbortMultipartUpload, ListParts, ListMultipartUploads), CopyObject and UploadPartCopy, DeleteObject, DeleteObjects and GetBucketLocation.
3. Path-style or virtual-hosted addressing, and whether ACL headers are sent, are per-connection toggles.
4. Provider presets set the defaults: AWS, Cloudflare R2, Backblaze B2, Wasabi and generic.
5. Credentials are a static access key and secret, with an optional session token. Reading `~/.aws` profiles and SSO are deferred.
6. Folders are key prefixes. Creating a folder writes a zero-byte marker object whose key ends in `/`.
7. Soto is the documented fallback if the hand-written client proves a burden.

The request-level detail is in [protocols.md](../protocols.md) section 7.

## Alternatives rejected

- **aws-sdk-swift (1.8.55)**: the heaviest build. It links aws-crt-swift, which is C code, and large generated service models; an open issue reports Xcode indexing stalls with the package. It is tuned for AWS itself, and its default integrity checksums need to be configured away for compatible stores. It would be worth its cost only if SSO or IAM Identity Center became a requirement.
- **Soto (7.18.1) as the first choice**: a good library with multipart upload, resume and custom endpoints. It brings async-http-client and the NIO stack plus logging, metrics, tracing and service-lifecycle packages into the engine, and replaces `URLSession`'s system proxy and trust behaviour with its own. For 16 operations that is more dependency than function. It stays the fallback.
- **Presigned URLs produced by a helper or SDK**: these do not remove the need for listing, multipart or delete calls, so a client is still required.

## Consequences

Good:

- No new dependency and the smallest binary.
- Full control over provider quirks: no checksum headers, ACL headers only on request, addressing per connection, region discovered from the `x-amz-bucket-region` header.
- The system proxy, VPN and certificate trust apply automatically.
- The signer is a pure function that can be tested against AWS's published test suite; the module is portable to Linux.
- Multipart resume is designed for the transfer engine: an aborted upload stays on the server and is continued after ListParts.

Bad:

- We own SigV4 edge cases: key encoding, spaces, `+` and non-ASCII characters in keys, session tokens and clock skew.
- We own XML parsing of responses and errors, and the differences between stores.
- New S3 features, and credential sources such as `~/.aws` profiles and SSO, are our work when wanted.
- Upload parts are buffered in memory so that their hash can be signed; this bounds part size and therefore object size in v1 ([protocols.md](../protocols.md) section 7.3).
- Rename is copy then delete, and is not atomic. A folder rename touches every object beneath it.
- S3 cannot set modification times, so sync cannot preserve them.
- Interrupted multipart uploads that are never resumed remain on the server and cost storage until aborted.

## Spikes

- **S10**: validate the signer with AWS's SigV4 test suite; run every operation against SeaweedFS, Cloudflare R2, Backblaze B2 and AWS with difficult keys and a session token; kill a 2 GB upload midway and resume it; copy an object larger than 5 GiB with UploadPartCopy. Pass is all operations on all four stores and an identical resumed object. If the signer or the quirks prove a lasting burden, S3 moves to Soto.

MinIO is not a test target: its repository is archived and its licence is AGPL-3.0 ([research/testing.md](../research/testing.md)).

Details: [protocols.md](../protocols.md) section 13.

## Sources

All checked 2026-12-27 in [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) (section B).

- aws-sdk-swift 1.8.55 (2026-12-23): https://github.com/awslabs/aws-sdk-swift/releases
- aws-sdk-swift size comparison and follow-ups: https://github.com/awslabs/aws-sdk-swift/issues/1510#issuecomment-2125020538
- smithy-swift HTTP clients: https://github.com/smithy-lang/smithy-swift/tree/main/Sources/ClientRuntime/Networking/Http
- Soto 7.18.1 (2026-12-09): https://github.com/soto-project/soto/releases
- soto-core dependencies: https://github.com/soto-project/soto-core/blob/main/Package.swift
- Soto multipart helpers: https://github.com/soto-project/soto/blob/main/Sources/Soto/Extensions/S3/S3%2Bmultipart.swift
- Cloudflare R2 S3 compatibility: https://developers.cloudflare.com/r2/api/s3/api/
- Backblaze B2 S3-compatible API: https://www.backblaze.com/docs/cloud-storage-s3-compatible-api
- AWS addressing styles: https://docs.aws.amazon.com/AmazonS3/latest/userguide/VirtualHosting.html
- SeaweedFS 4.59 (2026-12-21), Apache-2.0: https://github.com/seaweedfs/seaweedfs
- MinIO repository archived: https://github.com/minio/minio
- **Unverified**: absolute binary size of aws-sdk-swift for S3 only; whether aws-sdk-swift has a transfer manager; Soto's path-style behaviour for custom endpoints; the 2025 checksum breakage; endpoint templates of the Wasabi and Backblaze presets.
