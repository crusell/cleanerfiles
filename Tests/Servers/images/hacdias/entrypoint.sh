#!/bin/sh
# Version 6 takes only a bcrypt hash as password, which its own subcommand makes.
set -eu
hash=$(printf '%s\n' "$CFM_TEST_PASSWORD" | webdav bcrypt)
case $hash in '{bcrypt}'*) ;; *) hash="{bcrypt}$hash" ;; esac
export CFM_TEST_HACDIAS_HASH="$hash"
exec webdav -c /etc/webdav/config.yml
