use strict;
use warnings;
use Test::More;
use File::Spec ();
use File::Temp qw(tempdir);
use CPAN::HTTP::Client ();
use Local::HTTP::Tiny::PSGI qw(with_psgi);

# CPAN.pm's shipped client constructs HTTP::Tiny inside mirror().
my $client = CPAN::HTTP::Client->new;
my $dir = tempdir(TMPDIR => 1, CLEANUP => 1);
my $dest = File::Spec->catfile($dir, 'sample.dat');
my $url = 'https://mirror.test/authors/id/F/FI/FIXTURE/sample.dat';
my $bytes = "CPAN fixture\x00\xff\r\n";
my $modified = 'Mon, 01 Jan 2024 00:00:00 GMT';
my @requests;
my $fixture = sub {
    my ($env) = @_;
    push @requests, [$env->{PATH_INFO}, $env->{HTTP_IF_MODIFIED_SINCE}];
    return [304, [], []] if ($env->{HTTP_IF_MODIFIED_SINCE} || '') eq $modified;
    return [200, ['Content-Type' => 'application/octet-stream', 'Last-Modified' => $modified], [$bytes]];
};

my $connections = 0;
{
    no warnings 'redefine';
    local *HTTP::Tiny::_open_handle = sub { ++$connections; die "network disabled for test\n" };
    with_psgi($fixture, sub {
        my $first = $client->mirror($url, $dest);
        is $first->{status}, 200, 'unmodified CPAN.pm mirror downloaded the fixture';
        is file_bytes($dest), $bytes, 'real on-disk mirror preserves every byte';
        my $second = $client->mirror($url, $dest);
        is $second->{status}, 304, 'same CPAN.pm client performs conditional revalidation';
        ok $second->{success}, 'HTTP::Tiny mirror accepts 304';
        is file_bytes($dest), $bytes, '304 preserves the cached artifact';
    });
}
is_deeply \@requests, [
    ['/authors/id/F/FI/FIXTURE/sample.dat', undef],
    ['/authors/id/F/FI/FIXTURE/sample.dat', $modified],
], 'the app received a normal GET followed by the exact modification-date header';
is $connections, 0, 'CPAN.pm mirror opened no network connections';

done_testing;

sub file_bytes {
    my ($path) = @_;
    open my $file, '<:raw', $path or die "open $path: $!";
    local $/;
    return <$file>;
}
