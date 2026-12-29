# AWS Signature Version 4 test vectors

- Source: https://github.com/awslabs/aws-c-auth, directory `tests/aws-signing-test-suite/v4`, commit `24bae874ee6964b56f1ccc9aac6cae220f699907` (2026-12-16). The files in `v4/` are unmodified; each was checked against its git blob hash.
- Licence: Apache-2.0 (`SPDX-License-Identifier: Apache-2.0`), checked 2026-12-28. `LICENSE` and `NOTICE` here are the ones of that commit and must stay with the files. The vector directory has no licence file of its own.
- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
- The keys in the files are AWS's published example credentials, not real ones.
- Each directory holds a request, its context, and the canonical request, string to sign, signature and signed request in the header form and the query (presigned) form. The `v4a` (asymmetric) vectors were not taken.
