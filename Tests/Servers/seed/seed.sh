#!/bin/sh
# Gives a test server its files (docs/testing.md section 7).
#
# usage: sh seed.sh <root directory> [<uid>:<gid>]
#
# It removes and makes anew <root>/seed, <root>/denied and <root>/scratch, empties <root>/full if that exists, and
# touches nothing else.
#   seed     the tree of SeedTree.swift; Unit_VFS_SeedScript holds the two together
#   denied   a file and a directory with mode 000, for the permission checks
#   scratch  empty, for the tests to write in
# With an owner (the script then runs as root) seed and scratch belong to it and denied belongs to root, so that
# the test user can neither read nor delete what is in it.
#
# It needs a POSIX shell, perl and the POSIX tools, and runs on Alpine, Debian and macOS.

set -eu
unset CDPATH
umask 022

fail() {
    echo "seed.sh: $1" >&2
    exit 1
}

[ $# -ge 1 ] && [ -n "$1" ] || fail "usage: sh seed.sh <root directory> [<uid>:<gid>]"
[ -d "$1" ] || fail "no such directory: $1"
root=$(cd -- "$1" && pwd -P)
case $root in
/ | //) fail "refusing to seed the root of the file system" ;;
esac
owner=${2-}

for entry in "$root/seed" "$root/denied" "$root/scratch"; do
    # A caller that is not root cannot empty a directory that has lost a permission, such as denied/directory.
    if [ -d "$entry" ] && [ ! -L "$entry" ]; then
        find "$entry" -type d ! -perm -700 -exec chmod u+rwx {} \;
    fi
    rm -rf "$entry"
done
# The small file system of the disk-full tests: a mount point, so it cannot be removed itself.
if [ -d "$root/full" ] && [ ! -L "$root/full" ]; then
    find "$root/full" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
fi

perl - "$root" <<'PERL'
use strict;
# Native 64-bit integers: + and * wrap, as in SplitMix64.
use integer;

my $root = shift;
my $modified = 1577836800;    # 2020-01-01 00:00 UTC
my $block_size = 65536;
my %blocks;

# The block of SeededContent.swift: little-endian SplitMix64 words. `>>` keeps the sign here, hence the masks.
sub block {
    my ($seed) = @_;
    return $blocks{$seed} //= do {
        my $state = $seed;
        my @words;
        for (1 .. $block_size / 8) {
            $state += 0x9E3779B97F4A7C15;
            my $z = $state;
            $z = ($z ^ (($z >> 30) & 0x3FFFFFFFF)) * 0xBF58476D1CE4E5B9;
            $z = ($z ^ (($z >> 27) & 0x1FFFFFFFFF)) * 0x94D049BB133111EB;
            push @words, $z ^ (($z >> 31) & 0x1FFFFFFFF);
        }
        pack("q<*", @words);
    };
}

sub make_directory {
    my ($path) = @_;
    mkdir $path or die "seed.sh: mkdir $path: $!\n";
}

sub write_bytes {
    my ($path, $size, $next) = @_;
    open my $file, ">:raw", $path or die "seed.sh: create $path: $!\n";
    for (my $index = 0; $size > 0; $index++, $size -= $block_size) {
        print {$file} substr($next->($index), 0, $size < $block_size ? $size : $block_size)
            or die "seed.sh: write $path: $!\n";
    }
    close $file or die "seed.sh: close $path: $!\n";
}

# A file of the seed tree: the block repeats, with its index in its first 8 bytes.
sub seeded {
    my ($path, $size, $seed) = @_;
    write_bytes($path, $size, sub {
        my $block = block($seed);
        substr($block, 0, 8) = pack("q<", $_[0]);
        return $block;
    });
    utime $modified, $modified, $path or die "seed.sh: utime $path: $!\n";
}

my $seed = "$root/seed";
make_directory($_) for $seed, "$seed/empty", "$seed/many", "$seed/names";

seeded("$seed/many/file-$_", 1, 0) for 0 .. 4999;

# The exact bytes, as escapes so that no editor normalises them.
my @names = (
    "with some spaces", "-dash", ".dot", "hash#", "percent%41", "question?", "ampersand&", "plus+",
    "back\\slash", "single'quote", "double\"quote", "n" x 200, "composed-\xC3\xA9",
    "decomposed-e\xCC\x81", "emoji-\xF0\x9F\x98\x80",
);
seeded("$seed/names/$names[$_]", 16, 100 + $_) for 0 .. $#names;

seeded("$seed/.hidden", 16, 1);
seeded("$seed/size-$_", $_, $_) for 0, 1, 262143, 262144, 262145, 8388608;

for (["link-good", "size-1"], ["link-dangling", "missing"], ["link-loop", "link-loop"]) {
    my ($name, $target) = @$_;
    symlink $target, "$seed/$name" or die "seed.sh: symlink $name: $!\n";
}

# Last, because a new entry changes the time of its directory.
for ("$seed/empty", "$seed/many", "$seed/names", $seed) {
    utime $modified, $modified, $_ or die "seed.sh: utime $_: $!\n";
}

make_directory("$root/scratch");
make_directory("$root/denied");
write_bytes("$root/denied/file", 7, sub { "denied\n" });
make_directory("$root/denied/directory");
chmod 0, "$root/denied/file", "$root/denied/directory" or die "seed.sh: chmod: $!\n";
PERL

# Where `touch` cannot set the time of a link (no -h), the links keep the time they were made.
for link in link-good link-dangling link-loop; do
    TZ=UTC0 touch -h -t 202001010000.00 "$root/seed/$link" 2>/dev/null || :
done

if [ -n "$owner" ]; then
    # -h: the links themselves, never what they point at.
    chown -R -h "$owner" "$root/seed" "$root/scratch"
    chown -R -h 0:0 "$root/denied"
fi
