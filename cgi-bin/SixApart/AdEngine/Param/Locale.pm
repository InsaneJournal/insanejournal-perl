
package SixApart::AdEngine::Param::Locale;
use strict;
use warnings;
use base 'SixApart::AdEngine::Param';
use Carp;
use fields qw(
              country
              language
              );

sub init {
    my SixApart::AdEngine::Param::Locale $self = shift;
}

sub verify {
    my SixApart::AdEngine::Param::Locale $self = shift;
    carp "Need 2 char country" if $self->{country} && !length($self->{country}) == 2;
}

sub set_country {
    my SixApart::AdEngine::Param::Locale $self = shift;
    $self->{country} = shift;
    return $self;
}

sub country {
    my SixApart::AdEngine::Param::Locale $self = shift;
    return uc($self->{country});
}

sub language {
   my SixApart::AdEngine::Param::Locale $self = shift;
    return uc($self->{language});
}

1;
