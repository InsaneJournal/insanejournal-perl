package LJ::APIClient;

# Client for the liveopenjournal API, which is taking over pages from
# this code one at a time. A page asks the API for its data and, when
# the API is off, slow, down or answers anything unexpected, falls back
# to its own Perl code, so the API can never take a page down.
#
# Config:
#   $LJ::API_URL         base URL of the API, e.g. "http://api.internal:3001".
#                        Point it at a private address: a request that goes
#                        out through the public edge can be challenged by
#                        bot protection and hang.
#   %LJ::API_PAGES       page => 'on' (use the API) or 'compare' (render
#                        from Perl, also call the API and log differences).
#                        Pages not listed don't call the API.
#   $LJ::API_TIMEOUT     seconds per network step, default 0.5. HTTP::Tiny
#                        applies it to the connect and to each read, so a
#                        trickling answer can take a few times this.
#   $LJ::API_RETRY_AFTER seconds to stop calling the API after a failure,
#                        default 30, so an outage costs each web process
#                        one timeout per window instead of one per request.

use strict;
use HTTP::Tiny ();
use JSON::PP ();
use Encode ();

my $http;          # one per process, so keep-alive connections are reused
my $down_until = 0;

sub page_mode {
    my ($class, $page) = @_;
    return '' unless $LJ::API_URL;
    my $mode = $LJ::API_PAGES{$page} // '';
    return $mode eq 'on' || $mode eq 'compare' ? $mode : '';
}

# GETs $path (already URL-escaped) and returns the decoded JSON, or undef
# after a warning. Any status but 200 counts as a failure: the caller has
# already checked the journal, so a 404, 410 or redirect means the two
# disagree and the Perl answer is the one to trust.
sub get_json {
    my ($class, $path) = @_;
    return undef unless $LJ::API_URL;

    my $now = time();
    return undef if $now < $down_until;

    $http ||= HTTP::Tiny->new(
        agent        => "LJ-APIClient/1",
        timeout      => $LJ::API_TIMEOUT || 0.5,
        max_redirect => 0,
        keep_alive   => 1,
        verify_SSL   => 1,
    );
    # Pick up a changed timeout without a restart.
    $http->timeout($LJ::API_TIMEOUT || 0.5);

    (my $base = $LJ::API_URL) =~ s!/+$!!;
    my $res = $http->get("$base$path", { headers => { Accept => 'application/json' } });

    my $data;
    if ($res->{status} == 200) {
        $data = eval { _decode($res->{content}) };
    }
    unless (defined $data) {
        $down_until = $now + ($LJ::API_RETRY_AFTER // 30);
        my $why = $res->{status} == 599 ? $res->{content} : "$res->{status} $res->{reason}";
        $why = "bad JSON: $@" if $res->{status} == 200;
        $why =~ s/\s+/ /g;
        warn "LJ::APIClient: GET $path failed (" . substr($why, 0, 200) . "); using Perl code\n";
        return undef;
    }
    return $data;
}

sub _decode { JSON::PP->new->utf8->decode($_[0]) }

# Clears the pause after a failure.
sub _reset_for_tests { $down_until = 0 }

# A journal's public userpics, in the shape LJ::get_userpic_info returns
# with load_comments and load_urls, or undef if the API can't answer.
# Only active pics come back.
sub userpic_info {
    my ($class, $u) = @_;
    my $icons = $class->get_json("/api/v1/users/" . LJ::eurl($u->{user}) . "/icons");
    return undef unless ref $icons eq 'ARRAY';
    return icons_to_userpic_info($icons);
}

# The API speaks Unicode JSON; this code and the database work in UTF-8
# bytes, so strings are encoded back to bytes on the way in.
sub icons_to_userpic_info {
    my ($icons) = @_;
    my $bytes = sub { defined $_[0] ? Encode::encode_utf8("$_[0]") : undef };

    my $info = { pic => {}, kw => {}, comment => {} };
    foreach my $icon (@$icons) {
        return undef unless ref $icon eq 'HASH';
        my $id = $icon->{picid};
        return undef unless defined $id && $id =~ /^\d+$/ && $id > 0;
        foreach my $dim (qw(width height)) {
            return undef unless defined $icon->{$dim} && $icon->{$dim} =~ /^\d+$/;
        }
        my $pic = $info->{pic}{$id} = {
            picid  => $id + 0,
            width  => $icon->{width} + 0,
            height => $icon->{height} + 0,
            state  => 'N',
        };
        my $url = $bytes->($icon->{source_url});
        $pic->{url} = $url if defined $url && length $url;

        my $comment = $bytes->($icon->{comment});
        if (defined $comment && length $comment) {
            $pic->{comment} = $comment;
            $info->{comment}{$id} = $comment;
        }
        foreach my $kw (@{ ref $icon->{keywords} eq 'ARRAY' ? $icon->{keywords} : [] }) {
            $info->{kw}{ $bytes->($kw) } = $pic;
        }
    }
    return $info;
}

# Lists how two userpic_info structures differ, for 'compare' mode.
# Inactive pics are left out of $perl first, since the API never returns
# them. Empty list = same.
sub diff_userpic_info {
    my ($perl, $api) = @_;
    my @diffs;
    my %p = map { $_ => $perl->{pic}{$_} } grep { ($perl->{pic}{$_}{state} // '') eq 'N' } keys %{ $perl->{pic} || {} };
    my %a = %{ $api->{pic} || {} };

    foreach my $id (sort { $a <=> $b } keys %p) {
        push @diffs, "pic $id missing from API" unless $a{$id};
    }
    foreach my $id (sort { $a <=> $b } keys %a) {
        unless ($p{$id}) { push @diffs, "pic $id only in API"; next; }
        foreach my $f (qw(width height url)) {
            my ($x, $y) = ($p{$id}{$f} // '', $a{$id}{$f} // '');
            push @diffs, "pic $id $f differs" if $x ne $y;
        }
        my ($x, $y) = ($perl->{comment}{$id} // '', $api->{comment}{$id} // '');
        push @diffs, "pic $id comment differs" if $x ne $y;
    }

    my $kws = sub {
        my ($info, $ok) = @_;
        join "\0", sort map { "$_=$info->{kw}{$_}{picid}" } grep { $ok->{ $info->{kw}{$_}{picid} } } keys %{ $info->{kw} || {} };
    };
    push @diffs, "keywords differ" if $kws->($perl, \%p) ne $kws->($api, \%a);
    return @diffs;
}

1;
