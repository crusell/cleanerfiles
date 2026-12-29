#!/bin/sh
# Makes the folder that `scripts/test-servers record` lists over WebDAV (docs/testing.md section 7): the tree that spike
# S11 recorded, which is not the tree of seed.sh. `record` runs it in the container and removes <root>/recording
# afterwards.
#
# usage: sh recording.sh <root directory> <uid>:<gid>
#
# It needs a POSIX shell and the POSIX tools with truncate, and runs on Alpine and Debian.

set -eu
[ $# -eq 2 ] && [ -d "$1" ] || { echo "recording.sh: usage: sh recording.sh <root directory> <uid>:<gid>" >&2; exit 1; }
d=$1/recording
rm -rf "$d"
mkdir -p "$d/seed/sub dir" "$d/seed/dir.with.dot" "$d/seed/mål" "$d/seed-odd"

# 18 entries with the three folders above.
cd "$d/seed"
for n in 'a b.txt' 'åäö.txt' '日本語.txt' '100%.txt' '100%25.txt' 'plus+sign.txt' 'hash#tag.txt' 'what?.txt' 'semi;colon.txt' \
    "quote'single.txt" 'amp & <tag>.txt' '[brackets].txt' '.hidden' 'sub dir/inner.txt'; do printf 'hello world' >"$n"; done
: >empty.bin
truncate -s 5368709121 huge.bin

# Names that some servers change or leave out.
cd "$d/seed-odd"
printf x >"$(printf 'nfd-e\314\201.txt')"
printf x >'back\slash.txt'
printf x >"$(printf 'bad\377byte.txt')"
printf x >"$(printf 'ctl\001x.txt')"
printf x >"$(printf 'new\nline.txt')"
printf x >'trailing '
printf x >'colon:x.txt'

TZ=UTC0 find "$d" -exec touch -d '2024-02-29 12:34:56' {} +
chown -R "$2" "$d"
