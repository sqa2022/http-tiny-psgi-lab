# Test an HTTP::Tiny client against a PSGI application

This Perl test helper runs a client's own HTTP call against a local PSGI application. The client can construct its own `HTTP::Tiny` object. A test supplies an application and runs the existing client call inside `with_psgi`.

```perl
use HTTP::Tiny;
use Local::HTTP::Tiny::PSGI qw(with_psgi);

my $app = sub { return [201, ['Content-Type' => 'text/plain'], ['created']] };
my $reply = with_psgi($app, sub {
    return HTTP::Tiny->new->post('https://fixture.test/items', { content => 'item=42' });
});
print $reply->{status};  # 201
```

## Run the checks

Install the test dependencies, then run the suite from the repository root.

```sh
cpanm Plack HTTP::Message
prove -lv t
```

On Strawberry Perl 5.42.2 with Plack 1.0057, the 47 checks passed with both HTTP::Tiny 0.092 and 0.096. A control test intercepts any attempt to open a socket. Calling a client's own `post` with ordinary `Plack::Test` present reaches that guard and returns 599. The scoped adapter sends the same request to PSGI and returns 201. The request and response preserve a NUL byte, `0xFF` and CRLF.

The second test runs the `mirror` method from CPAN.pm's `CPAN::HTTP::Client`. On the first call it writes the returned bytes to a temporary file. On the second it sends `If-Modified-Since`, receives 304 and keeps the original bytes. Both requests go through the library's own HTTP::Tiny object. This test requires CPAN.pm.

The suite also covers form encoding, a 303 redirect, repeated response headers, data callbacks and restoration of the original client after a scope exits. The prototype installs a temporary in-process handle using a private HTTP::Tiny method. It buffers bodies and runs the app synchronously. All clients in the active scope see the same application. Those details matter when evaluating support for another HTTP::Tiny release or a test suite that mixes several origins.

The code and tests are available under the same terms as Perl 5 itself.
