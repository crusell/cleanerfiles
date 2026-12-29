#!/bin/sh
# Makes the password files from the environment and the fixed file of /public/, then runs httpd.
set -eu
printf '%s\n' "$CFM_TEST_PASSWORD" | htpasswd -c -i /tmp/htpasswd "$CFM_TEST_USER"
# htdigest asks twice, and reads standard input when there is no terminal.
printf '%s\n%s\n' "$CFM_TEST_PASSWORD" "$CFM_TEST_PASSWORD" | htdigest -c /tmp/htdigest dav "$CFM_TEST_USER" >/dev/null
# The workers, uid 1000, read both.
chmod 644 /tmp/htpasswd /tmp/htdigest
echo "hello" >/srv/public/hello.txt
exec httpd -DFOREGROUND
