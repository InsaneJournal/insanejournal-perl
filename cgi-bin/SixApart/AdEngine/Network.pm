
package SixApart::AdEngine::Network;
use strict;
use warnings;
use base 'SixApart::AdEngine::Base';
use Carp;
use fields qw( alternate_urls );

sub alternate_url {
    my SixApart::AdEngine::Network $self = shift;
    my ($width, $height) = @_;

    return '' unless $width && $height;

    return '' unless defined $self->{alternate_urls}->{$width}->{$height};

    my @ads = @{$self->{alternate_urls}->{$width}->{$height}};

    return '' unless @ads;

    return $ads[int rand @ads];
}

sub add_alternate_url {
    my SixApart::AdEngine::Network $self = shift;
    my %opts = @_;

    my $width  = delete $opts{width};
    my $height = delete $opts{height};
    my $url    = delete $opts{url};

    Carp::croak "Too many parameters: " . join(', ', keys %opts) if %opts;
    Carp::croak "Invalid width: $width"   unless $width =~ /^\d+$/;
    Carp::croak "Invalid height: $height" unless $height =~ /^\d+$/;

    push @{$self->{alternate_urls}->{$width}->{$height}}, $url;

    return 1;
}

1;
