#!/bin/sh
# Makes the password file from the environment, then runs nginx.
set -eu
printf '%s\n' "$CFM_TEST_PASSWORD" | htpasswd -c -i /tmp/htpasswd "$CFM_TEST_USER"
chmod 644 /tmp/htpasswd
exec nginx -g 'daemon off;'
