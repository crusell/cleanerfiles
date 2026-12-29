#!/bin/sh
# Prepares the test user and the configuration, then becomes vsftpd. It also runs again on `docker compose restart`,
# when the user and the files exist already. /generated is a read-only mount whose files belong to another uid.
# The container needs `init: true`: as process 1, vsftpd ends after its first session.
set -eu

fail() {
    echo "vsftpd entrypoint: $1" >&2
    exit 64
}

conf=${VSFTPD_CONF:-}
user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}
home=/home/test

if [ -z "$conf" ] || ! [ -f "/etc/vsftpd/conf/$conf.conf" ]; then
    fail "unknown VSFTPD_CONF '$conf'; known: $(cd /etc/vsftpd/conf && echo *.conf | sed 's/\.conf//g')"
fi
[ -n "$user" ] || fail "CFM_TEST_USER is empty"
[ -n "$password" ] || fail "CFM_TEST_PASSWORD is empty"
[ -d /generated/pki/tls ] || fail "no TLS certificates in /generated; run the pki image first"

# --- User ---
if ! id "$user" >/dev/null 2>&1; then
    adduser -D -H -u 1000 -h "$home" -s /bin/sh "$user"
fi
echo "$user:$password" | chpasswd 2>/dev/null || fail "could not set the password of $user"
mkdir -p "$home"
# Not recursive: the seed has entries that belong to root on purpose.
chown "$user:$user" "$home"
chmod 755 "$home"

# --- Configuration: vsftpd cannot include a file ---
cat /etc/vsftpd/conf/common.inc "/etc/vsftpd/conf/$conf.conf" >/etc/vsftpd/vsftpd.conf

exec /usr/sbin/vsftpd /etc/vsftpd/vsftpd.conf
