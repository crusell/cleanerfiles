#!/bin/sh
# Prepares the test user and the keys, then becomes dropbear. It also runs again on `docker compose restart`, when the
# user and the files exist already. /generated is a read-only mount whose files belong to another uid.
set -eu

fail() {
    echo "dropbear entrypoint: $1" >&2
    exit 64
}

user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}
home=/home/test
generated=/generated

[ -n "$user" ] || fail "CFM_TEST_USER is empty"
[ -n "$password" ] || fail "CFM_TEST_PASSWORD is empty"
[ -f "$generated/pki/hostkeys/dropbear" ] || fail "no host key for dropbear in $generated; run the pki image first"

# --- User ---
if ! id "$user" >/dev/null 2>&1; then
    adduser -D -H -u 1000 -h "$home" -s /bin/ash "$user"
fi
echo "$user:$password" | chpasswd 2>/dev/null || fail "could not set the password of $user"
mkdir -p "$home"
# Not recursive: the seed has entries that belong to root on purpose.
chown "$user:$user" "$home"
chmod 755 "$home"

# --- Keys ---
rm -f /etc/dropbear/host_key
dropbearconvert openssh dropbear "$generated/pki/hostkeys/dropbear" /etc/dropbear/host_key >/dev/null 2>&1 ||
    fail "could not convert the host key"
# Dropbear reads the keys in the home, as the user, and refuses them if others can write the file or a folder above it.
# seed.sh leaves .ssh alone.
install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
install -m 600 -o "$user" -g "$user" "$generated/keys/authorized_keys" "$home/.ssh/authorized_keys"

# No -R: the host key is the generated one.
exec /usr/sbin/dropbear -F -E -r /etc/dropbear/host_key -p 22
