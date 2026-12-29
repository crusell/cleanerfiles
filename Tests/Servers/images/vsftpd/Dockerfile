# vsftpd server of the FTP test services. VSFTPD_CONF chooses one of the configurations in conf/.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
# perl is for the seed scripts.
RUN apk add --no-cache vsftpd perl
COPY conf/ /etc/vsftpd/conf/
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
EXPOSE 21
ENTRYPOINT ["entrypoint.sh"]
