package Test::FakeApache;

use strict;
use warnings;

use HTTP::Response;

use Carp qw(croak);

my %handlers;

sub new {
    my ($class, %opts) = @_;
    my $handlers = {};
    my $self = bless {
        handlers => $handlers,
        init => delete $opts{PerlInitHandler},
        docroot => delete $opts{DocumentRoot},
    }, $class;

    Apache::push_handlers($self, PerlInitHandler => delete $opts{PerlInitHandler})
        if $opts{PerlInitHandler};

    croak("unknown arguments: " . join(", ", keys %opts)) if %opts;

    if (my $init_handler = $handlers->{PerlChildInitHandler}) {
        $init_handler->();
    }
    return $self;
}

sub POST {
    my ($class, %opts) = @_;

    my $form = delete $opts{form} || [];
    $form = [ %$form ] if ref($form) eq 'HASH';

    croak("Uneven list of form keys/values")
        unless (@$form % 2 == 0);

    my @tuples;

    while (@$form) {
        my $key = shift @$form;
        my $val = shift @$form;
        push @tuples, uri_escape($key) . "=" . uri_escape($val);
    }

    my $content = join '&', @tuples;

    my $content_length = length($content);

    my $original_headers = delete $opts{headers} || {};
    my $headers = {
        'Content-Length' => $content_length,
        'Content-Type' => "application/x-www-form-urlencoded",
        %$original_headers
    };

    $opts{method} = 'POST';

    return $class->new_request(
        %opts,
        content => $content,
        headers => $headers
    );
}

sub new_request {
    my ($self, %opts) = @_;
    my $r = bless {
        server => $self,
        uri  => delete $opts{uri},
        args  => delete $opts{args},
        content => delete $opts{content},
        headers => {},
        pnotes => {},
        notes => {},
        method => Apache::Constants::M_GET(),
        output_buffer => '',
        res_headers => {},
        handlers => { %handlers },
    }, "Test::FakeApache::Request";

    if (my $hds = delete $opts{headers}) {
        foreach my $k (keys %$hds) {
            $r->{headers}{lc $k} = $hds->{$k};
        }
    }

    if (my $method = delete $opts{method}) {
        if ($method =~ /\D/) {
            $method = Test::FakeApache::Request::METHOD_TO_N($method);
        }
        $r->{method} = $method;
    }

    croak("unknown arguments: " . join(", ", keys %opts)) if %opts;
    return $r;
}

sub new_from_httprequest {
    my $class = shift;
    my $req = shift;

    my %headers;

    foreach my $key ($req->header_field_names) {
        $headers{$key} = $req->header($key);
    }

    my $uri = $req->uri;

    $uri =~ s!https?://([^/]+)!!;
    my $host = $headers{Host} = $1;

    return $class->new_request(
        uri => $uri,
        args => '',
        content => $req->content,
        headers => \%headers,
        method => $req->method,
    );
}

our $active_r;
sub run {
    my ($self, $r) = @_;

    local $active_r;

    if (ref $r and $r->isa("HTTP::Request")) {
        $active_r = $self->new_from_httprequest($r);
    } else {
        $active_r = $r;
    }

    $self->{init}->($active_r);
    foreach my $p (qw(PerlTransHandler PerlHandler cleanup)) {
        $active_r->run_phase($p);
    }

    my $output = $active_r->{output_buffer};

    return HTTP::Response->parse($output);
}

sub _docroot {
    my $self = shift;
    Carp::croak("No DocumentRoot configured for test apache server") unless $self->{docroot};
    return $self->{docroot};
}

sub Apache::request { return $active_r }

sub Apache::push_handlers {
    my $class = shift;
    croak("expected only 2 args") unless @_ == 2;
    my ($phase, $code) = @_;
    push @{ $handlers{$phase} ||= [] }, $code;
}

############################################################################

package Test::FakeApache::Request;
use strict;
use Carp qw(croak);
use HTTP::Date qw(time2str);
use Apache::Constants qw(:common REDIRECT HTTP_NOT_MODIFIED
                         HTTP_MOVED_PERMANENTLY HTTP_MOVED_TEMPORARILY
                         M_GET M_TRACE M_OPTIONS);

# arbitrary made-up order/numbers

BEGIN {
    my %symbols = (
        GET     => 1,
        HEAD    => 2,
        POST    => 3,
        OPTIONS => 4,
        TRACE   => 5,
    );

    my %numbers;

    while (my ($symbol, $number) = each %symbols) {
        eval "sub Apache::Constants::M_$symbol () { $number }";
        $numbers{$number} = $symbol;
    }

    sub N_TO_METHOD { return $numbers{$_[0]} }
    sub METHOD_TO_N { return $symbols{$_[0]} }
}

# verified correct:
sub Apache::Constants::OK () { 0 }
sub Apache::Constants::DECLINED () { -1 }
sub Apache::Constants::FORBIDDEN () { 403 }
sub Apache::Constants::NOT_FOUND () { 404 }

# Apache2::Const stubs for mod_perl 2 compat
sub Apache2::Const::OK      () { 0  }
sub Apache2::Const::DECLINED () { -1 }
sub Apache2::Const::FORBIDDEN () { 403 }
sub Apache2::Const::NOT_FOUND () { 404 }
sub Apache2::Const::REDIRECT () { 302 }
sub Apache2::Const::HTTP_NOT_MODIFIED () { 304 }
sub Apache2::Const::HTTP_MOVED_PERMANENTLY () { 301 }
sub Apache2::Const::HTTP_MOVED_TEMPORARILY () { 302 }
sub Apache2::Const::DONE    () { -2 }
sub Apache2::Const::M_GET     () { 0 }
sub Apache2::Const::M_POST    () { 2 }
sub Apache2::Const::M_OPTIONS () { 5 }
sub Apache2::Const::M_TRACE   () { 6 }

sub dir_config {
    my $self = shift;
    # TODO: not implemented.  fuck it?
    return;
}

sub document_root {
    my $self = shift;
    return $self->{server}->_docroot;
}

sub uri { $_[0]{uri} }

sub args {
    my $self = shift;
    my $args = $self->{args} || "";

    if (wantarray) {
        return map { split /=/, $_, 2 } split /&/, $args;
    } else {
        return $args;
    }
}

sub content {
    my $self = shift;

    return unless defined $self->{content};

    # Apache docs say this function only returns data once, so we delete it now.
    my $content = delete $self->{content};

    return $content unless wantarray;

    my @tuples = split /&/, $content;

    my @form; # Can't be a hash, keys can exist multiple times.

    foreach my $tuple (@tuples) {
        # TODO Is this correct or do we drop everything from the second = on?
        my ($key, $value) = split /=/, $tuple, 2;
        push @form, ($key, $value);
    }
    return @form;
}

sub read {
    my $self = shift;
    my $bufref = \$_[0];

    unless (defined $$bufref) {
        $$bufref = '';
    }

    my ($bytes_to_read, $offset) = @_[1,2];
    $offset ||= 0;

    my $read = substr($self->{content}, 0, $bytes_to_read, '');
    substr($$bufref, $offset) = $read;

    return length($read);
}

sub path_info {
    # TODO: not yet
    return;
}

sub header_in {
    my ($self, $key) = @_;
    return $self->{headers}{lc $key};
}

sub content_type {
    my $self = shift;
    if (@_) {
        return $self->{content_type} = shift;
    }
    return $self->{content_type};
}

sub no_cache {} # TODO

sub header_out {
    my $self = shift;
    if (@_ == 2) {
        my ($header, $value) = @_;
        $self->{res_headers}->{$header} = $value;
    } else {
        Carp::cluck("Unable to handle call");
    }
}

sub set_last_modified {
    my $self = shift;
    my $last_modified = shift;

    die "Last modified time not defined in set_last_modified"
        unless defined $last_modified;

    $self->header_out("Last-Modified", time2str($last_modified));
}

sub meets_conditions {
    my $self = shift;

    unless($self->status == Apache::Constants::OK) {
        return Apache::Constants::OK;
    }

    if (my $im = $self->header_in('If-Match')) {
        die "Unhandled If-Match condition";
    } elsif (my $iums = $self->header_in('If-Unmodified-Since')) {
        die "Unhandled If-Unmodified-Since condition";
    }

    if (my $inm = $self->header_in('If-None-Match')) {
        die "Unhandled If-None-Match";
    } elsif (my $ims = $self->header_in('If-Modified-Since')) {
        die "Unhandled If-Modified-Since";
    }

    return Apache::Constants::OK;
}

sub send_http_header {
    my $self = shift;

    my %headers = %{$self->{res_headers}};

    if (@_) {
        $headers{'Content-Type'} = shift;
    }

    my $bufref = \$self->{output_buffer};

    $$bufref .= "$self->{status_code} $self->{status_message}\n";

    while (my ($header, $value) = each %headers) {
        $$bufref .= "$header: $value\n";
    }

    $$bufref .= "\n";
}

sub print {
    my $self = shift;

    my $bufref = \$self->{output_buffer};

    while (@_) {
        my $dataarg = shift;
        my $ref = ref $dataarg ? $dataarg : \$dataarg;
        $$bufref .= $$ref;
    }

}

sub header_only { 0 }

sub is_main { 1 }
sub is_initial_req { 1 }

sub status {
    my $self = shift;
    if (@_) {
        $self->{status_message} = '';
        return $self->{status_code} = shift;
    }
    return $self->{status_code} || 200;
}

sub status_line {
    my $self = shift;
    my $line = shift;

    my ($code, $message) = split /\s+/, $line, 2;
    $self->{status_code} = $code;
    $self->{status_message} = $message;
}

sub set_handlers {
    my ($self) = shift;
    croak("expected only 2 args") unless @_ == 2;
    my ($phase, $codelist) = @_;
    $self->{handlers}{$phase} = $codelist;
}

sub register_cleanup {
    my $self = shift;
    croak("expected only 1 arg") unless @_ == 1;
    my $code = shift;
    push @{ $self->{handlers}{"cleanup"} ||= [] }, $code;
}

sub push_handlers {
    my ($self) = shift;
    croak("expected only 2 args") unless @_ == 2;
    my ($phase, $code) = @_;
    push @{ $self->{handlers}{$phase} ||= [] }, $code;
}

sub handler { die "Unknown handler: $_[1]" unless $_[1] eq "perl-script" }  # do nothing.

sub log_error {
    my ($self, $msg) = @_;
    warn "ERROR: [$msg]\n";
}

sub run_phase {
    my ($self, $phase) = @_;
    foreach my $code (@{ $self->{handlers}{$phase} || [] }) {
        $code->($self);
    }
}

sub method {
    my $self = shift;
    return N_TO_METHOD($self->method_number);
}

sub method_number {
    my $self = shift;
    my $method = $self->{method} || croak("No method defined");
}

sub pnotes {
    my $self = shift;
    if (@_ == 2) {
        $self->{pnotes}{shift} = shift;
    } else {
        $self->{pnotes}{shift};
    }
}

sub notes {
    my $self = shift;
    if (@_ == 2) {
        my ($k, $v) = @_;
        $self->{notes}{$k} = $v;
    } else {
        my $k = shift;
        return $self->{notes}{$k};
    }
}

sub err_headers_out {
    my $self = shift;
    return $self->{err_headers_out} ||= Test::FakeApache::Table->new;
}

sub connection {
    my $self = shift;
    return $self->{connection} ||= Test::FakeApache::Connection->new;
}

############################################################################

package Test::FakeApache::Table;
use strict;
sub new {
    my $class = shift;
    return bless {}, $class;
}

sub add {
    my ($self, $key, $value) = @_;
    $self->{lc $key} = $value;
}

############################################################################

package Test::FakeApache::Connection;
use strict;

sub new {
    my $class = shift;
    return bless {}, $class;
}

sub remote_ip {
    my $self = shift;
    return "127.0.0.1";
}


1;
