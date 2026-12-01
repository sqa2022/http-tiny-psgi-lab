use strict;
use warnings;
use Test::More;
use HTTP::Tiny ();
use HTTP::Request ();
use Plack ();
use Plack::Test ();
use Local::HTTP::Tiny::PSGI qw(with_psgi);

diag "Perl $^V; HTTP::Tiny $HTTP::Tiny::VERSION; Plack $Plack::VERSION";

# This represents business code that constructs its own unmodified user agent.
sub submit_sample {
    my ($payload) = @_;
    return HTTP::Tiny->new(default_headers => { 'X-Client' => 'sample' })->post(
        'https://fixture.test:8443/samples/a%20b?sort=a%2Bb',
        { headers => { 'X-Series' => ['one', 'two'] }, content => $payload },
    );
}

my @visits;
my ($last, $received);
my $app = sub {
    my ($env) = @_;
    $last = $env;
    my $path = $env->{PATH_INFO};
    push @visits, [$env->{REQUEST_METHOD}, $path];
    if ($path eq '/redirect') {
        return [303, [Location => '/result'], ['redirect body']];
    }
    if ($path eq '/result') {
        return [200, ['Set-Cookie' => 'a=1', 'Set-Cookie' => 'b=2'], ['res', 'ult']];
    }
    if ($path eq '/delayed') {
        return sub {
            my ($respond) = @_;
            my $writer = $respond->([201, ['Content-Type' => 'text/plain']]);
            $writer->write('part-');
            $writer->write('two');
            $writer->close;
        };
    }
    $received = '';
    my $input = $env->{'psgi.input'};
    while ($input->read(my $part, 8192)) {
        $received .= $part;
    }
    return [201, ['Content-Type' => 'application/octet-stream'], [$received]];
};

my $native_request = \&HTTP::Tiny::_request;
my $open_attempts = 0;
my $payload = "zero\0\xFF\r\nlast";
{
    # The control records socket-creation attempts and forbids actual network I/O.
    no warnings 'redefine';
    local *HTTP::Tiny::_open_handle = sub { ++$open_attempts; die "network disabled for test\n"; };

    my $plain = Plack::Test->create($app);
    is $plain->request(HTTP::Request->new(GET => 'https://fixture.test/result'))->code,
        200, 'plain Plack::Test can call the fixture with an HTTP::Request';
    my $control = submit_sample($payload);
    is $control->{status}, 599, 'plain Plack does not route a self-created HTTP::Tiny client';
    like $control->{content}, qr/network disabled for test/, 'control intercepted the native transport';
    is $open_attempts, 1, 'one normal connection attempt in the control';
    is scalar @visits, 1, 'only the explicit Plack request reached the app';

    my $existing = HTTP::Tiny->new;
    my $cached = bless {}, 'ConnectionMarker';
    $existing->{handle} = $cached;
    with_psgi($app, sub {
        my $result = submit_sample($payload);
        is $result->{status}, 201, 'unchanged HTTP::Tiny client reaches the app';
        ok $result->{success}, 'native success flag';
        is $result->{reason}, 'Created', 'HTTP reason phrase';
        is $result->{content}, $payload, 'binary content including CRLF round trips byte for byte';
        is $last->{PATH_INFO}, '/samples/a b', 'escaped path is decoded once';
        is $last->{QUERY_STRING}, 'sort=a%2Bb', 'encoded query is preserved';
        is $last->{'psgi.url_scheme'}, 'https', 'HTTPS reported to the app';
        is $last->{SERVER_PORT}, 8443, 'non-default port preserved';
        is $last->{HTTP_HOST}, 'fixture.test:8443', 'Host contains the explicit port';
        is $last->{HTTP_X_CLIENT}, 'sample', 'default HTTP::Tiny request header reaches the app';
        is $last->{HTTP_X_SERIES}, 'one, two', 'repeated request header values reach PSGI';
        is $last->{CONTENT_LENGTH}, length($payload), 'entity length is measured in bytes';
        is $last->{CONTENT_TYPE}, 'application/octet-stream', 'native default content type is preserved';

        my @chunks = ("a\0", "\xFFb");
        my $stream = $existing->post('http://fixture.test/upload', {
            content => sub { shift @chunks },
        });
        is $stream->{content}, "a\0\xFFb", 'callback request body reaches PSGI as entity bytes';
        is $last->{CONTENT_LENGTH}, 4, 'buffered entity advertises its decoded length';
        ok !defined $last->{HTTP_TRANSFER_ENCODING}, 'wire-only chunk framing omitted from PSGI';

        my $form = $existing->post_form('http://fixture.test/form', { value => 'x y&z' });
        is $form->{content}, 'value=x+y%26z', 'native post_form encoding reaches the app';
        is $last->{CONTENT_TYPE}, 'application/x-www-form-urlencoded', 'native form type';

        my $redirect = $existing->post('http://fixture.test/redirect');
        is_deeply [@visits[-2, -1]], [['POST', '/redirect'], ['GET', '/result']], 'native 303 changes method';
        is $redirect->{url}, 'http://fixture.test/result', 'resolved redirect URL';
        is $redirect->{redirects}[0]{status}, 303, 'native redirect history';
        is_deeply $redirect->{headers}{'set-cookie'}, ['a=1', 'b=2'], 'repeated response headers keep order';
        my $no_redirect = HTTP::Tiny->new(max_redirect => 0)->get('http://fixture.test/redirect');
        is $no_redirect->{status}, 303, 'per-client redirect limit still applies';

        my $delivered = '';
        my $delayed = $existing->get('http://fixture.test/delayed', {
            data_callback => sub { $delivered .= $_[0] },
        });
        is $delayed->{status}, 201, 'synchronously completed PSGI writer status';
        is $delivered, 'part-two', 'data_callback receives the complete response bytes';
        is $delayed->{content}, '', 'streamed bytes are not duplicated in the returned content';
        my $too_big = HTTP::Tiny->new(max_size => 2)->get('http://fixture.test/result');
        like $too_big->{content}, qr/exceeds the maximum/, 'native max_size handling';

        my $inner = sub { [202, [], ['inner']] };
        is with_psgi($inner, sub { $existing->get('http://fixture.test/result')->{content} }),
            'inner', 'nested scopes choose their own app';
        is $existing->get('http://fixture.test/result')->{content}, 'result', 'outer scope restored';
    });
    is $existing->{handle}, $cached, 'an existing client keeps its pre-test connection marker';
    delete $existing->{handle};
    is $open_attempts, 1, 'the adapter made zero connection attempts';

    eval { with_psgi($app, sub { die "stop fixture\n" }); };
    is $@, "stop fixture\n", 'exceptions propagate';
    is \&HTTP::Tiny::_request, $native_request, 'original method restored even after an exception';
    is submit_sample($payload)->{status}, 599, 'outside the scope the unchanged client uses the normal transport again';
    is $open_attempts, 2, 'only the two negative controls tried the network';
}

done_testing;
