#!/bin/sh
# Makes the SSH keys, the SSH certificate authorities, the TLS test CA and the certificates of the TLS servers.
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
# A write, not `[ -w ]`: the virtiofs mount of Colima shows the folder as root's with mode 755, and takes the write.
probe="$output/.writable-$$"
if ! : >"$probe" 2>/dev/null; then
    echo "make-pki: $output is not writable for uid $(id -u)" >&2
    exit 73
fi
rm -f "$probe"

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

# --- TLS test CA and server certificates ---
mkdir "$work/ca" tls

# configure <common name> <subject alternative names>: writes the configuration for the next certificates. Not the one
# of the system, because OpenSSL and LibreSSL ship different ones. The names are written into it, because LibreSSL reads
# none from the environment and ignores -subj here.
configure() {
    cat >"$work/ca/openssl.cnf" <<EOF
[req]
distinguished_name = name
prompt = no
[name]
CN = $1
[root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[server]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
subjectAltName = $2
[ca]
default_ca = test_ca
[test_ca]
certificate = $work/pki/ca.pem
private_key = $work/pki/ca.key
database = $work/ca/index
serial = $work/ca/serial
new_certs_dir = $work/ca
default_md = sha256
policy = policy
unique_subject = no
x509_extensions = server
[policy]
commonName = supplied
EOF
}
: >"$work/ca/index"
# Random, because a client may remember a certificate of an earlier CA with the same name.
echo "01$(openssl rand -hex 16)" >"$work/ca/serial"

# tls_key <file>
tls_key() {
    (umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out "$1")
}

# server_certificate <name> <validity as options of openssl ca>: signed by the test CA
server_certificate() {
    name=$1
    shift
    tls_key "tls/$name.key"
    openssl req -new -config "$work/ca/openssl.cnf" -key "tls/$name.key" -out "$work/ca/request"
    if ! openssl ca -batch -notext -config "$work/ca/openssl.cnf" "$@" -in "$work/ca/request" \
        -out "tls/$name.pem" 2>"$work/ca/log"; then
        cat "$work/ca/log" >&2
        exit 1
    fi
}

# A CA certificate has no names, so these are not used.
configure "CleanerFiles test CA" DNS:unused.example.test
tls_key ca.key
openssl req -x509 -new -config "$work/ca/openssl.cnf" -extensions root -key ca.key -sha256 -days 3650 -out ca.pem

# macOS refuses server certificates that are valid for more than 825 days.
configure localhost DNS:localhost,IP:127.0.0.1
server_certificate localhost -days 825
server_certificate expired -startdate 20190101000000Z -enddate 20200101000000Z
tls_key tls/selfsigned.key
openssl req -x509 -new -config "$work/ca/openssl.cnf" -extensions server -key tls/selfsigned.key -sha256 -days 825 \
    -out tls/selfsigned.pem
configure wrong.example.test DNS:wrong.example.test
server_certificate wronghost -days 825
# SFTPGo runs as uid 1000 and could not read it otherwise. The key is worth nothing: only the tests trust its CA.
chmod 644 tls/localhost.key
rm -rf "$work/ca"

cd "$output"
mv "$work/pki" pki
mv "$work/keys" keys
rmdir "$work"
echo "make-pki: keys and certificates are ready"
