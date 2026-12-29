#!/bin/sh
# Prepares the test user, then becomes smbd. It also runs again on `docker compose restart`, when the user and the files
# exist already.
set -eu

fail() {
    echo "samba entrypoint: $1" >&2
    exit 64
}

user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}

[ -n "$user" ] || fail "CFM_TEST_USER is empty"
[ -n "$password" ] || fail "CFM_TEST_PASSWORD is empty"

if ! id "$user" >/dev/null 2>&1; then
    adduser -D -H -u 1000 -h /home/test -s /sbin/nologin "$user"
fi
# Not recursive: the seed has entries that belong to root on purpose.
mkdir -p /home/test /home/share
chown "$user:$user" /home/test /home/share
chmod 755 /home/test /home/share

# Samba has passwords of its own.
printf '%s\n%s\n' "$password" "$password" | smbpasswd -a -s "$user" >/dev/null ||
    fail "could not set the password of $user"

exec smbd --foreground --no-process-group --debug-stdout
