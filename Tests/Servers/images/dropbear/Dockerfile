# Dropbear server of the legacy scp tests: no sftp-server, and the ls of BusyBox.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
# dropbear-convert turns the generated host key into Dropbear's format; perl is for the seed script; bash, fish and tcsh
# are login shells of the shell-injection tests.
RUN apk add --no-cache dropbear dropbear-convert dropbear-scp perl bash fish tcsh && ! test -e /usr/lib/ssh/sftp-server
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
EXPOSE 22
ENTRYPOINT ["entrypoint.sh"]
