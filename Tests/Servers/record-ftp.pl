#!/usr/bin/perl
# Records the listings of one test server over plain FTP and prints them as a file of
# Sources/TestSupport/Fixtures/listings, see the README.md there. scripts/test-servers record runs it.
#
# usage: CFM_TEST_USER=... CFM_TEST_PASSWORD=... perl record-ftp.pl <port> <server> <version>
#
# The expectations below each line come from what is known of the seed tree (seed/seed.sh) and from the documented
# rules, never from our parser. A seed entry with another time, or a line that is no known entry, ends the recording.
# Core modules only; it runs on macOS and Linux.
use strict;
use warnings;
use IO::Socket::INET;
use POSIX qw(strftime);

@ARGV == 3 or die "usage: record-ftp.pl <port> <server> <version>\n";
my ($port, $server, $version) = @ARGV;
my ($user, $password) = @ENV{qw(CFM_TEST_USER CFM_TEST_PASSWORD)};
defined $user && defined $password or die "record-ftp.pl: CFM_TEST_USER and CFM_TEST_PASSWORD are not set\n";

# For the whole recording, so that no read can wait without end.
$SIG{ALRM} = sub { die "record-ftp.pl: time-out\n" };
alarm 60;

# --- The seed tree: name => [kind, size, link target] ---

my %seed = (
    seed => {
        (map { $_ => ["directory"] } qw(empty many names)),
        ".hidden" => ["file", 16],
        (map { ("size-$_" => ["file", $_]) } 0, 1, 262143, 262144, 262145, 8388608),
        # The size of a link is the length of its target.
        map { $_->[0] => ["symlink", length $_->[1], $_->[1]] }
            ["link-good", "size-1"], ["link-dangling", "missing"], ["link-loop", "link-loop"],
    },
    "seed/names" => {
        map { $_ => ["file", 16] }
            "with some spaces", "-dash", ".dot", "hash#", "percent%41", "question?", "ampersand&", "plus+",
            "back\\slash", "single'quote", "double\"quote", "n" x 200, "composed-\xC3\xA9",
            "decomposed-e\xCC\x81", "emoji-\xF0\x9F\x98\x80",
    },
);

# --- FTP ---

sub connect_to {
    my ($to) = @_;
    return IO::Socket::INET->new(PeerAddr => "127.0.0.1:$to", Timeout => 10)
        // die "record-ftp.pl: cannot connect to port $to: $!\n";
}

my $control = connect_to($port);

# The next reply: its code and its lines without CR and LF.
sub reply {
    my @lines;
    while (defined(my $line = <$control>)) {
        $line =~ s/\r?\n\z//;
        push @lines, $line;
        # A reply of several lines ends with the code of its first line and a space.
        my ($code) = $line =~ /^(\d{3}) /;
        return ($code, @lines) if defined $code && index($lines[0], $code) == 0;
    }
    die "record-ftp.pl: the server closed the connection\n";
}

sub expect {
    my ($what, $codes) = @_;
    my ($code, @lines) = reply();
    $code =~ /^(?:$codes)$/ or die "record-ftp.pl: $what: @lines\n";
    return @lines;
}

sub command {
    my ($line, $codes) = @_;
    print {$control} "$line\r\n";
    # The password is in no message.
    my ($verb) = $line =~ /^(\S+)/;
    return expect($verb eq "PASS" ? $verb : $line, $codes);
}

# The lines that the server sends for `LIST` or `MLSD` of a folder, without CR.
sub listing {
    my ($line) = @_;
    my ($passive) = command("PASV", "227");
    my @numbers = $passive =~ /(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)/
        or die "record-ftp.pl: PASV: $passive\n";
    my $data = connect_to($numbers[4] * 256 + $numbers[5]);
    command($line, "125|150");
    my $bytes = do { local $/; <$data> };
    close $data;
    expect($line, "226");
    return map { s/\r\z//r } split /\n/, $bytes // "";
}

# --- Expectations ---

# What a line of `LIST` or `MLSD` of a folder must give, in the form of the corpus. Dies for a line that is not of
# the seed tree. `$seen` collects the names.
sub expectation {
    my ($command, $folder, $line, $seen) = @_;
    my ($type, $name, $kind, $size, $target, $time, $on_time);
    if ($command eq "LIST") {
        return "dropped" if $line =~ /^total \d+$/;
        ($type, my ($listed_size, $date, $rest)) =
            $line =~ /^(\S)\S{9}\s.*?\s(\d+) ([A-Z][a-z]{2} [ \d]?\d +(?:\d\d:\d\d|\d{4})) (.*)$/
            or die "record-ftp.pl: $command $folder: not a known entry: $line\n";
        return "dropped" if $type eq "d" && ($rest eq "." || $rest eq "..");
        $kind = {d => "directory", "-" => "file", l => "symlink", L => "symlink"}->{$type} // "";
        ($name, $target) = $kind eq "symlink" ? split(/ -> /, $rest, 2) : ($rest);
        $size = $listed_size;
        ($time, $on_time) = ("2020-01-01", $date =~ /^Jan [ 0]?1 +2020$/);
    } else {
        my ($facts, $rest) = $line =~ /^(.*?;) (.*)$/
            or die "record-ftp.pl: $command $folder: not a known entry: $line\n";
        my %facts = map { /^([^=]*)=(.*)$/ ? (lc $1 => $2) : () } split /;/, $facts;
        $type = lc($facts{type} // "");
        return "dropped" if $type eq "cdir" || $type eq "pdir";
        $kind = {file => "file", dir => "directory", "os.unix=symlink" => "symlink"}->{$type} // "";
        $name = $rest;
        $size = $facts{size};
        ($time, $on_time) = ("2020-01-01 00:00:00Z", ($facts{modify} // "") eq "20200101000000");
    }

    my $known = $seed{$folder}{$name} or die "record-ftp.pl: $command $folder: not a known entry: $line\n";
    my ($known_kind, $known_size, $known_target) = @$known;
    $on_time or die "record-ftp.pl: $command $folder: the time of $name is not 2020-01-01: $line\n";
    # A server can list a link as a file; the line then means a file.
    my $fits = $kind eq $known_kind || ($kind eq "file" && $known_kind eq "symlink");
    $fits &&= ($size // -1) == $known_size unless $kind eq "directory";
    $fits &&= $target eq ($known_target // "") if defined $target;
    $fits or die "record-ftp.pl: $command $folder: $name is not as seeded: $line\n";
    $seen->{$name} = 1;
    # `L` is how Go, and so SFTPGo, writes the mode of a link. The rules for `LIST` have no such type
    # (docs/protocols.md section 6.7), so the line does not parse.
    return "skipped" if $type eq "L";
    return join "\t", $kind, $kind eq "directory" ? "-" : $known_size, $time, $target // "-", $name;
}

# --- The recording ---

expect("greeting", "220");
command("USER $user", "331");
command("PASS $password", "230");
my ($system) = command("SYST", "215");
$system =~ s/^215 //;
my @features = command("FEAT", "211");
# Without the first and the last line.
@features = map { s/^ +//r } @features[1 .. $#features - 1];
command("TYPE I", "200");

my @commands = ("LIST");
# `MLST` in the reply stands for `MLSD` too (RFC 3659 section 7.8).
push @commands, "MLSD" if grep { /^MLS[DT]\b/i } @features;

my $output = "# Source: scripts/test-servers record, $server $version\n"
    . "# Licence: MIT, as this project\n"
    . "# Taken: " . strftime("%Y-%m-%d", localtime) . "\n"
    . "# SYST: $system\n"
    . join("", map { "# FEAT: $_\n" } @features);
for my $command (@commands) {
    $output .= "# Command: $command\n";
    for my $folder ("seed", "seed/names") {
        my %seen;
        for my $line (listing("$command $folder")) {
            $output .= "$line\n=> " . expectation($command, $folder, $line, \%seen) . "\n";
        }
        for my $name (sort grep { !$seen{$_} } keys %{$seed{$folder}}) {
            print STDERR "record-ftp.pl: $server: $command $folder does not list $name\n";
        }
    }
}
command("QUIT", "221");
binmode STDOUT;
print $output;
