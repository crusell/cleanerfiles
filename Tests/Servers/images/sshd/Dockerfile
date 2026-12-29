# OpenSSH server of the SSH test services. SSHD_CONF chooses one of the configurations in conf/.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 AS base
# openssh-client-common has the scp program, which legacy scp needs on the server; iproute2-tc is for netem in the
# fault tier; perl is for the seed script.
RUN apk add --no-cache openssh-server-pam openssh-client-common google-authenticator linux-pam iproute2-tc perl
COPY conf/ /etc/ssh/conf/
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
EXPOSE 22
ENTRYPOINT ["entrypoint.sh"]

# sshd-nosftp: the legacy scp tests list with GNU ls there.
FROM base AS nosftp
RUN apk add --no-cache coreutils

# Last, so that a build without a target gives the image of the other SSH services.
FROM base
