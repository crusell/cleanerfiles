# hacdias/webdav of the WebDAV test service; its configuration is config/hacdias. The upstream image has no perl, which
# the seed script needs, so the program is copied from it into Alpine.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
RUN apk add --no-cache perl && mkdir -p /home/test && chown 1000:1000 /home/test
COPY --from=hacdias/webdav:v6.0.2@sha256:dbacdc20c9384cb527bd97692086894f0000004b6cab658bd2dd3a29bb46a5db /bin/webdav /usr/local/bin/webdav
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
USER 1000:1000
ENTRYPOINT ["entrypoint.sh"]
