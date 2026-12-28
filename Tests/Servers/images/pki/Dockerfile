# One-shot image that makes every key and certificate of the test servers. See make-pki.sh.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
RUN apk add --no-cache openssh-keygen openssl
# ssh-keygen refuses to run for a uid without a passwd entry. The container runs as the host user, whose uid is not
# known here, so make-pki.sh must be able to add that entry itself.
RUN chmod 666 /etc/passwd
COPY --chmod=755 make-pki.sh /usr/local/bin/make-pki.sh
ENTRYPOINT ["make-pki.sh"]
