#!/usr/lib/perl

package SixApart::AdEngine;
use strict;
use warnings;
use SixApart::AdEngine::Params;
use SixApart::AdEngine::Param;
use SixApart::AdEngine::Policy;
use fields qw(adsense yieldmanager policy testing);
use base qw(SixApart::AdEngine::Base);
our $VERSION = 1;



#
# country     -> iso code
# language    -> iso code
# url         -> url of page
# type        -> user|content
# width       -> are you stupid?
# height      -> why are you reading this comment?
# ?gender     -> m|f
# ?age        -> integer
# ?categories -> ARTS,POPC,TECH
# ?interests  -> foo,bar
# ?accttype   -> string representing user's account type

sub verify_policy {
    my SixApart::AdEngine $self = shift;
    $self->has_unsafe("policy")
        unless $self->{policy} && $self->{policy}->isa("SixApart::AdEngine::Policy");
}

sub verify_adsense {
    my SixApart::AdEngine $self = shift;
    $self->has_unsafe("adsense")
        unless $self->{adsense} && $self->{adsense}->isa("SixApart::AdEngine::Network::AdSense");
}

sub verify_yieldmanager {
    my SixApart::AdEngine $self = shift;
    $self->has_unsafe("yieldmanager")
        unless $self->{yieldmanager} && $self->{yieldmanager}->isa("SixApart::AdEngine::Network::YieldManager");
}

sub process {
    my SixApart::AdEngine $self = shift;
    my %params = @_;

    my SixApart::AdEngine::Param::Locale $locale = SixApart::AdEngine::Param::Locale->new();
    $locale->{country}  = delete($params{country});
    $locale->{language} = delete($params{language});

    my SixApart::AdEngine::Param::Page $page = SixApart::AdEngine::Param::Page->new();
    $page->{url}     = delete($params{url});
    $page->{channel} = delete($params{channel});
    $page->{search_term} = delete($params{search_term});
    $page->set_type( delete($params{type}) );
    $page->{contents} = delete($params{contents});


    my SixApart::AdEngine::Param::Dimension $dimension = SixApart::AdEngine::Param::Dimension->new();
    $dimension->{width}  = delete($params{width});
    $dimension->{height} = delete($params{height});

    my SixApart::AdEngine::Param::Person $person = SixApart::AdEngine::Param::Person->new();
    $person->{age}        = delete($params{age})        if exists $params{age};
    $person->{categories} = delete($params{categories}) if exists $params{categories};
    $person->{gender}     = delete($params{gender})     if exists $params{gender};
    $person->{interests}  = delete($params{interests})  if exists $params{interests};
    $person->{accttype}  = delete($params{accttype})  if exists $params{accttype};


    Carp::croak "Too many parameters: " . join(', ', keys %params) if %params;

    my $params = SixApart::AdEngine::Params->new(
                                                 page       => $page,
                                                 locale     => $locale,
                                                 dimension  => $dimension,
                                                 person     => $person,
                                                 );
    # clean out all xss from params
    $params->verify();

    my $policy = $self->policy;
    Carp::croak "No policy defined" unless $policy;

    my $network = $policy->select($params, $self);

    return $network->make_ad_string($params, $policy, $self);
}

sub policy {
    my SixApart::AdEngine $self = shift;
    return $self->{policy};
}

sub networks {
    my SixApart::AdEngine $self = shift;
    return ($self->{yieldmanager}, $self->{adsense});
}

sub testing {
    my SixApart::AdEngine $self = shift;
    return $self->{testing} || 0;
}

1;
