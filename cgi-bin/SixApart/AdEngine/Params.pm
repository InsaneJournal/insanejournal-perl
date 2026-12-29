
package SixApart::AdEngine::Params;
use strict;
use warnings;
use base 'SixApart::AdEngine::Base';
use fields qw(
              dimension
              locale
              page
              person
);


sub locale {
    my SixApart::AdEngine::Params $self = shift;
    return $self->{locale};
}

sub dimension {
    my SixApart::AdEngine::Params $self = shift;
    return $self->{dimension};
}

sub page {
    my SixApart::AdEngine::Params $self = shift;
    return $self->{page};
}

sub person {
    my SixApart::AdEngine::Params $self = shift;
    return $self->{person};
}


# FIXME: this is all redundant, need refactoring love

sub verify_page {
    my SixApart::AdEngine::Params $self = shift;
    $self->has_unsafe("page")
        unless $self->{page} && $self->{page}->isa("SixApart::AdEngine::Param::Page");
    $self->{page}->verify();
}

sub verify_person {
    my SixApart::AdEngine::Params $self = shift;
    $self->has_unsafe("person")
        unless $self->{person} && $self->{person}->isa("SixApart::AdEngine::Param::Person");
    $self->{person}->verify();
}

sub verify_dimension {
    my SixApart::AdEngine::Params $self = shift;
    $self->has_unsafe("dimension")
        unless $self->{dimension} && $self->{dimension}->isa("SixApart::AdEngine::Param::Dimension");
    $self->{dimension}->verify();
}

sub verify_locale {
    my SixApart::AdEngine::Params $self = shift;
    $self->has_unsafe("locale")
        unless $self->{locale} && $self->{locale}->isa("SixApart::AdEngine::Param::Locale");
    $self->{locale}->verify();
}


1;
