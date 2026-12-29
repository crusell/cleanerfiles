# Samba server of the SMB mount tests, which run on macOS only.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
# perl is for the seed script.
RUN apk add --no-cache samba-server samba-common-tools perl
COPY smb.conf /etc/samba/smb.conf
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
EXPOSE 445
ENTRYPOINT ["entrypoint.sh"]
