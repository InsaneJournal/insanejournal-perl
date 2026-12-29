
package SixApart::AdEngine::Param::Page;
use strict;
use warnings;
use fields qw(url type channel search_term contents);
use base 'SixApart::AdEngine::Param';

sub contents {
    my SixApart::AdEngine::Param::Page $self = shift;
    return $self->{contents};
}

sub verify_contents {
    my SixApart::AdEngine::Param::Page $self = shift;

#   the Policy/LiveJournal.pm escapes this anyway, so we're just saying it's fine.  it used to be:
#    $self->has_unsafe("content")
#        unless $self->{content} =~/[\<\>]/;
    1;
}

sub url {
    my SixApart::AdEngine::Param::Page $self = shift;
    return $self->{url};
}

sub verify_url {
    my SixApart::AdEngine::Param::Page $self = shift;
    # these get ejsed later so explicitly don't check them
}

sub verify_channel {
    my SixApart::AdEngine::Param::Page $self = shift;
    $self->has_unsafe("channel")
        unless $self->{channel} =~/^[A-Za-z0-9\-]*$/;
}

sub verify_search_term {
    my SixApart::AdEngine::Param::Page $self = shift;
    $self->has_unsafe("search_term")
        unless 1; #$self->{search_term} =~/^[A-Za-z0-9 %\-_\.:\+]*$/;
}

sub type {
    my SixApart::AdEngine::Param::Page $self = shift;
    return $self->{type};
}

sub channel {
    my SixApart::AdEngine::Param::Page $self = shift;
    return $self->{channel};
}

sub search_term {
    my SixApart::AdEngine::Param::Page $self = shift;
    return $self->{search_term};
}

sub is_content {
    my SixApart::AdEngine::Param::Page $self = shift;
    return 1 if $self->{type} eq 'content';
}

sub is_user {
    my SixApart::AdEngine::Param::Page $self = shift;
    return 1 if $self->{type} eq 'user';
}

sub set_type {
    my SixApart::AdEngine::Param::Page $self = shift;
    my $type = shift;
    Carp::croak "Type needs to be either user or content, not '$type'" unless($type eq 'content' || $type eq 'user');
    $self->{type} = $type;
    return $self;
}
1;



