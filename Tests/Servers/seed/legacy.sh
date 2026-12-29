#!/bin/sh
# Makes a directory of files whose names are not UTF-8, as an old FTP server has them (docs/testing.md section 6).
#
# usage: sh legacy.sh <directory> [<uid>:<gid>]
#
# It removes the directory and makes it anew. scripts/test-servers runs it for vsftpd-legacy only. The file system of
# macOS refuses such names. It needs a POSIX shell and perl.
set -eu

if [ $# -lt 1 ] || [ -z "$1" ] || [ "$1" = / ]; then
    echo "usage: sh legacy.sh <directory> [<uid>:<gid>]" >&2
    exit 1
fi
rm -rf "$1"

perl - "$1" <<'PERL'
use strict;
my $directory = shift;
my $modified = 1577836800;    # 2020-01-01 00:00 UTC
# The exact bytes, as escapes so that no editor converts them.
my @names = (
    "latin1-caf\xE9.txt",                      # ISO-8859-1: cafe with an acute accent
    "latin1-\xE5\xE4\xF6.txt",                 # ISO-8859-1: a with ring, a and o with diaeresis
    "cp1251-\xEF\xF0\xE8\xE2\xE5\xF2.txt",     # Windows-1251: "privet", hello in Russian
    "sjis-\x93\xFA\x96\x7B.txt",               # Shift_JIS: "nihon", Japan
    "sjis-\x95\x5C.txt",                       # Shift_JIS: "hyo", table; its second byte is a backslash
);
mkdir $directory or die "legacy.sh: mkdir $directory: $!\n";
for my $name (@names) {
    my $path = "$directory/$name";
    open my $file, ">:raw", $path or die "legacy.sh: create $path: $!\n";
    print {$file} "legacy\n" or die "legacy.sh: write $path: $!\n";
    close $file or die "legacy.sh: close $path: $!\n";
    utime $modified, $modified, $path or die "legacy.sh: utime $path: $!\n";
}
# Last, because a new entry changes the time of the directory.
utime $modified, $modified, $directory or die "legacy.sh: utime $directory: $!\n";
PERL

[ -z "${2-}" ] || chown -R "$2" "$1"
