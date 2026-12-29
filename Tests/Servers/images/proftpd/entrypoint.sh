#!/bin/sh
# Prepares the test user, then becomes ProFTPD. It also runs again on `docker compose restart`, when the user and the
# files exist already. /generated is a read-only mount whose files belong to another uid.
set -eu

fail() {
    echo "proftpd entrypoint: $1" >&2
    exit 64
}

conf=${PROFTPD_CONF:-}
user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}
home=/home/test

if [ -z "$conf" ] || ! [ -f "/etc/proftpd/cfm/$conf.conf" ]; then
    fail "unknown PROFTPD_CONF '$conf'; known: $(cd /etc/proftpd/cfm && echo *.conf | sed 's/\.conf//g')"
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

# For the scoreboard file.
mkdir -p /var/run/proftpd

exec /usr/sbin/proftpd --nodaemon --config "/etc/proftpd/cfm/$conf.conf"
