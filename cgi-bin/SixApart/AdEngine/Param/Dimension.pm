
package SixApart::AdEngine::Param::Dimension;
use strict;
use warnings;
use base 'SixApart::AdEngine::Param';
use fields qw(height width);


sub width {
    my SixApart::AdEngine::Param::Dimension $self = shift;
    return $self->{width};
}

sub height {
    my SixApart::AdEngine::Param::Dimension $self = shift;
    return $self->{height};
}

1;
