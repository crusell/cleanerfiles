#!/bin/sh
# Prepares the test user and the keys, then becomes sshd. It also runs again on `docker compose restart`, when the
# user and the files exist already. /generated is a read-only mount whose files belong to another uid.
set -eu

fail() {
    echo "sshd entrypoint: $1" >&2
    exit 64
}

conf=${SSHD_CONF:-}
user=${CFM_TEST_USER:-}
password=${CFM_TEST_PASSWORD:-}
home=/home/test
generated=/generated

if [ -z "$conf" ] || ! [ -f "/etc/ssh/conf/$conf.conf" ]; then
    fail "unknown SSHD_CONF '$conf'; known: $(cd /etc/ssh/conf && echo *.conf | sed 's/\.conf//g')"
fi
[ -n "$user" ] || fail "CFM_TEST_USER is empty"
[ -n "$password" ] || fail "CFM_TEST_PASSWORD is empty"
[ -f "$generated/pki/hostkeys/$conf" ] || fail "no host key for '$conf' in $generated; run the pki image first"

# --- User ---
if ! id "$user" >/dev/null 2>&1; then
    adduser -D -H -u 1000 -h "$home" -s /bin/sh "$user"
fi
echo "$user:$password" | chpasswd 2>/dev/null || fail "could not set the password of $user"
mkdir -p "$home"
# Not recursive: the seed has entries that belong to root on purpose.
if [ "$conf" = chroot ]; then
    # sshd refuses a ChrootDirectory that anybody but root can write.
    chown root:root "$home"
else
    chown "$user:$user" "$home"
fi
chmod 755 "$home"

# --- Keys, as root-owned copies outside the home ---
install -m 600 "$generated/pki/hostkeys/$conf" /etc/ssh/host_key
install -m 644 "$generated/keys/authorized_keys" /etc/ssh/authorized_keys
case "$conf" in
main)
    install -m 644 "$generated/pki/hostkeys/main-cert.pub" /etc/ssh/host_key-cert.pub
    install -m 644 "$generated/pki/ssh_user_ca.pub" /etc/ssh/user_ca.pub
    ;;
totp)
    # The file of google-authenticator: the secret on the first line, then options that start with a quotation mark.
    # Without DISALLOW_REUSE and RATE_LIMIT, tests may log in more than once within 30 s.
    (umask 077 && printf '%s\n" TOTP_AUTH\n' "$(cat "$generated/keys/totp_secret")" >/etc/ssh/totp)
    # Only the code is asked for; the public key is the first factor.
    cat >/etc/pam.d/sshd <<'PAM'
auth     required  pam_google_authenticator.so secret=/etc/ssh/totp user=root
account  required  pam_permit.so
session  required  pam_permit.so
PAM
    ;;
esac

# sshd wants an absolute path, because it runs itself again for each connection.
exec /usr/sbin/sshd.pam -D -e -f "/etc/ssh/conf/$conf.conf"
