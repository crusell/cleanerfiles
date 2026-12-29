# Health check of the servers without `nc`: connects to every port that it is given, and fails at the first that refuses.
# Used by httpd and nginx-dav.
use strict;
use IO::Socket::INET;

die "listening.pl: no port\n" unless @ARGV;
for my $port (@ARGV) {
    IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $port, Timeout => 2)
        or die "listening.pl: nothing listens on $port\n";
}
