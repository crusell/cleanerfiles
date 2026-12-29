#!/bin/sh
# Prepares the test users, then becomes smbd. It also runs again on `docker compose restart`, when the users and the
# files exist already.
set -eu

fail() {
    echo "samba entrypoint: $1" >&2
    exit 64
}

user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}

[ -n "$user" ] || fail "CFM_TEST_USER is empty"
[ -n "$password" ] || fail "CFM_TEST_PASSWORD is empty"

# add_user <name> <uid>: Samba has passwords of its own.
add_user() {
    id "$1" >/dev/null 2>&1 || adduser -D -H -u "$2" -h /home/test -s /sbin/nologin "$1"
    printf '%s\n%s\n' "$password" "$password" | smbpasswd -a -s "$1" >/dev/null || fail "could not set the password of $1"
}

add_user "$user" 1000
# Only for the wrong password: macOS goes on with a session that this user has once signed in to.
add_user "$user-refused" 1001
# Not recursive: the seed has entries that belong to root on purpose.
mkdir -p /home/test /home/share
chown "$user:$user" /home/test /home/share
chmod 755 /home/test /home/share

exec smbd --foreground --no-process-group --debug-stdout
