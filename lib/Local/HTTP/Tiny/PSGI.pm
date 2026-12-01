package Local::HTTP::Tiny::PSGI;

use strict;
use warnings;
use Carp qw(croak);
use Exporter 'import';
use HTTP::Tiny ();
use HTTP::Request ();
use Plack::Test::MockHTTP ();

our @EXPORT_OK = qw(with_psgi);

# Capture this once so nested scopes call HTTP::Tiny, not the outer scope.
my $native_request = \&HTTP::Tiny::_request;

sub with_psgi {
    my ($app, $run) = @_;
    croak 'Usage: with_psgi($app, $code)' unless ref($app) eq 'CODE' && ref($run) eq 'CODE';
    my $server = Plack::Test::MockHTTP->new($app);

    # The native method consumes its cached handle before it opens a socket.
    # Localizing that slot also leaves an existing client's connection intact.
    no warnings 'redefine';
    local *HTTP::Tiny::_request = sub {
        my ($client) = @_;
        local $client->{handle} = bless { server => $server }, 'Local::HTTP::Tiny::PSGI::Handle';
        return $native_request->(@_);
    };
    return $run->();
}

package Local::HTTP::Tiny::PSGI::Handle;

sub can_reuse { 1 }
sub connected { 0 }
sub close     { return }

sub write_request {
    my ($self, $request) = @_;
    my $url = "$request->{scheme}://$request->{host_port}$request->{uri}";
    my $message = HTTP::Request->new($request->{method}, $url);
    for my $name (keys %{ $request->{headers} }) {
        my $value = $request->{headers}{$name};
        my @values = ref($value) eq 'ARRAY' ? @$value : ($value);
        $message->push_header($name => $_) for @values;
    }

    die "Request trailers are outside this prototype\n" if $request->{trailer_cb};
    my $body = '';
    if (my $next = $request->{cb}) {
        while (defined(my $chunk = $next->())) {
            last unless length $chunk;
            utf8::downgrade($chunk, 1) or die "Wide character in request body\n";
            $body .= $chunk;
        }
    }
    my $length = $message->content_length;
    die "Content-Length does not match request body\n" if defined($length) && $length != length($body);
    # A PSGI app receives decoded entity bytes, not the HTTP chunk framing.
    if (defined(my $encoding = $message->header('Transfer-Encoding'))) {
        die "Unsupported request transfer encoding: $encoding\n" unless lc($encoding) eq 'chunked';
        $message->remove_header('Transfer-Encoding');
    }
    $message->content($body);
    $self->{response} = $self->{server}->request($message);
    return;
}

sub read_response_header {
    my ($self) = @_;
    my $response = $self->{response};
    die "Expected a final PSGI response\n" unless $response && $response->code >= 200;
    my %headers;
    for my $name ($response->headers->header_field_names) {
        my @values = $response->header($name);
        $headers{lc $name} = @values == 1 ? $values[0] : \@values;
    }
    return {
        status   => $response->code,
        reason   => $response->message,
        protocol => $response->protocol || 'HTTP/1.1',
        headers  => \%headers,
    };
}

sub read_body {
    my ($self, $deliver, $response) = @_;
    my $body = $self->{response}->content;
    $deliver->($body, $response) if length $body;
    return 1;
}

1;
