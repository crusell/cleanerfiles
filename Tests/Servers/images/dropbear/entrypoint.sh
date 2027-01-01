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

# --- Users of the legacy scp tests (M7-T10): login shells other than sh, and one whose start-up file prints ---
# Each is the test user's name with a suffix, with the same password. The main user above is unchanged.
add_shell_user() {
    name="$user-$1"
    shell=$2
    grep -qx "$shell" /etc/shells || echo "$shell" >>/etc/shells
    if ! id "$name" >/dev/null 2>&1; then
        adduser -D -H -u "$3" -h "/home/$name" -s "$shell" "$name"
    fi
    echo "$name:$password" | chpasswd 2>/dev/null || fail "could not set the password of $name"
    install -d -m 755 -o "$name" -g "$name" "/home/$name"
}
add_shell_user bash /bin/bash 1001
add_shell_user fish /usr/bin/fish 1002
add_shell_user tcsh /bin/tcsh 1003
add_shell_user noisy /bin/bash 1004
# bash reads .bashrc when the server runs a command, so this prints before every script, on both streams, and ends
# with text without a newline, as `printf 'Welcome '` or `tput clear` leave it.
printf '%s\n' 'echo "Welcome from .bashrc"' 'echo "A warning from .bashrc" >&2' \
    'printf "No newline from .bashrc "' 'printf "No newline on stderr " >&2' >"/home/$user-noisy/.bashrc"
chown "$user-noisy:$user-noisy" "/home/$user-noisy/.bashrc"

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
