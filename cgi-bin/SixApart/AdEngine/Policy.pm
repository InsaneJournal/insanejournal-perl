
package SixApart::AdEngine::Policy;
use base qw(SixApart::AdEngine::Base);
use strict;
use warnings;
use fields qw( engine_override );

#
# Policy objects get the params object and have to return
# the object type that is then to process the request
#

# Called while making the AdSense code to add additional paramaters
sub adsense_extra {};

sub engine_override {
    my SixApart::AdEngine::Policy $self   = shift;

    $self->{'engine_override'} = shift;
}

1;



