#!/bin/sh
# Makes the SSH keys, the SSH certificate authorities and the TLS test CA.
#
# usage: make-pki.sh [<output directory>]
#
# The directory must exist; the default is /generated, the writable mount of the container. Run the container with
# `--user <uid>:<gid>` of the host user, so that the files belong to that user on Linux too. It also runs on macOS, with
# the system's ssh-keygen and LibreSSL.
#
# Everything is made in .incomplete in that directory and moved into place last: the output is complete only when both
# keys/ and pki/ exist. Each run makes everything anew and replaces what an earlier run left, complete or not.
set -eu
output=${1:-/generated}

if [ -z "${CFM_TEST_USER:-}" ]; then
    echo "make-pki: CFM_TEST_USER is not set" >&2
    exit 64
fi
if ! [ -w "$output" ]; then
    echo "make-pki: $output is not writable for uid $(id -u)" >&2
    exit 73
fi

# ssh-keygen ends with "No user exists for uid ..." without this entry. macOS keeps its accounts elsewhere, so this asks
# id, which prints nothing or the number for an unknown uid.
if ! id -un 2>/dev/null | grep -q '[^0-9]'; then
    echo "pki:x:$(id -u):$(id -g)::/tmp:/bin/sh" >>/etc/passwd
fi

umask 022
work=$output/.incomplete
rm -rf "$work" "$output/keys" "$output/pki"
mkdir -p "$work/keys" "$work/pki/hostkeys"

# secret <file>: writes standard input to a file that only its owner can read.
secret() {
    (umask 077 && cat >"$1")
}

# new_key <file> <ssh-keygen type options>: a key pair without a passphrase and with a neutral comment.
new_key() {
    file=$1
    shift
    ssh-keygen -q -N '' -C "cfmtest-$(basename "$file")" -f "$file" "$@"
}

# --- User keys ---
cd "$work/keys"
openssl rand -hex 24 | secret passphrase
new_key id_ed25519 -t ed25519
new_key id_ecdsa -t ecdsa -b 256
new_key id_rsa -t rsa -b 3072
for key in id_ed25519 id_ecdsa id_rsa; do
    cp -p "$key" "${key}_enc"
    cp -p "$key.pub" "${key}_enc.pub"
    ssh-keygen -q -p -P '' -N "$(cat passphrase)" -f "${key}_enc" >/dev/null
done
cat id_ed25519.pub id_ecdsa.pub id_rsa.pub >authorized_keys

# 32 random characters of the base32 alphabet are the encoding of 20 random bytes.
{ LC_ALL=C tr -dc 'A-Z2-7' </dev/urandom | head -c 32; echo; } | secret totp_secret

# --- SSH certificate authorities and host keys ---
cd "$work/pki"
new_key ssh_user_ca -t ed25519
new_key ssh_host_ca -t ed25519
for host in main totp chroot nosftp bastion bastion-noforward inner dropbear; do
    new_key "hostkeys/$host" -t ed25519
done
new_key hostkeys/altkey -t rsa -b 3072
ssh-keygen -q -s ssh_host_ca -h -I cfmtest-main -n 127.0.0.1,localhost,sshd-main -V always:forever hostkeys/main.pub

# The public key of id_cert is not in authorized_keys: only its certificate opens the door.
new_key ../keys/id_cert -t ed25519
ssh-keygen -q -s ssh_user_ca -I cfmtest-user -n "$CFM_TEST_USER" -V always:forever ../keys/id_cert.pub

# --- TLS test CA ---
(umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out ca.key)
openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=CleanerFiles test CA" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.pem

cd "$output"
mv "$work/pki" pki
mv "$work/keys" keys
rmdir "$work"
echo "make-pki: keys and certificates are ready"
