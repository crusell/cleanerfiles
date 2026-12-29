#!/bin/sh
# Fills the two templates with the keys of this `up`, inside the container only, and starts SeaweedFS. awk takes the
# keys from its environment, so that they are in no argument list.
set -eu
mkdir -p /tmp/cfm
for name in s3 iam; do
    awk '{
        gsub(/@KEY@/, ENVIRON["CFM_TEST_S3_ACCESS_KEY"])
        gsub(/@SECRET@/, ENVIRON["CFM_TEST_S3_SECRET_KEY"])
        gsub(/@SIGNING@/, ENVIRON["CFM_TEST_S3_STS_KEY"])
        print
    }' "/cfm/$name.json.template" >"/tmp/cfm/$name.json"
done
exec /entrypoint.sh mini -dir=/data -bucket=cfmtest,cfmtest-second -s3.config=/tmp/cfm/s3.json \
    -s3.iam.config=/tmp/cfm/iam.json -s3.domainName=s3.localhost -s3.allowBackslashInKey -master.telemetry=false \
    -webdav=false -admin.ui=false
