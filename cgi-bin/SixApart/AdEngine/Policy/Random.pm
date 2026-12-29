
package SixApart::AdEngine::Policy::Random;
use base qw(SixApart::AdEngine::Policy);
use strict;
use warnings;

# select a random policy

sub select {
    my SixApart::AdEngine::Policy::Random $self   = shift;
    my SixApart::AdEngine::Params         $params = shift;
    my SixApart::AdEngine                 $engine = shift;

    my @networks = $engine->networks;
    my $network = $networks[int rand @networks];
    return $network;
}

sub adsense_channel_id { 1 }

sub adsense_extra { "" }

sub YMSectionID { 1 }

sub yieldmanager_extra { "" }

1;
