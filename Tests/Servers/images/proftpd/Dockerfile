# ProFTPD server of the nightly FTP services. PROFTPD_CONF chooses one of the configurations in conf/.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
# perl is for the seed script.
RUN apk add --no-cache proftpd proftpd-mod_tls perl
COPY conf/ /etc/proftpd/cfm/
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
EXPOSE 21
ENTRYPOINT ["entrypoint.sh"]
