
package SixApart::AdEngine::Param::Person;
use strict;
use warnings;
use base 'SixApart::AdEngine::Param';
use fields qw(age accttype categories gender interests);


sub age {
    my SixApart::AdEngine::Param::Person $self = shift;
    return $self->{age};
}

sub accttype {
    my SixApart::AdEngine::Param::Person $self = shift;
    return $self->{accttype};
}

sub verify_categories {
    my SixApart::AdEngine::Param::Person $self = shift;
    undef $self->{'categories'}
	unless $self->{categories} =~/^[\w, &]*$/;
}

sub verify_interests {
    my SixApart::AdEngine::Param::Person $self = shift;
    undef $self->{'interests'}
	unless $self->{interests} =~/^[\w, ]*$/;
}

sub set_categories {
    my SixApart::AdEngine::Param::Person $self = shift;
    my $categories = shift;

    $self->{categories} = $categories;

    $self->verify_categories;

    return $self;
}

sub categories {
    my SixApart::AdEngine::Param::Person $self = shift;
    my $num = shift; # How many of the categories do they want?

    return '' unless $self->{categories};

    my @cats = split(',', $self->{categories});

    return $self->{categories} if @cats <= $num;

    # Pick random ones to return
    my @ret;
    while (@ret < $num) {
        my $i = int rand @cats;
        next unless $cats[$i];
        push @ret, $cats[$i];
        delete $cats[$i];
    }

    return join(',', @ret);
}

sub interests {
    my SixApart::AdEngine::Param::Person $self = shift;
    my $num = shift; # How many of the categories do they want?

    return '' unless $self->{interests};

    my @ints = split(',', $self->{interests});

    return $self->{interests} if @ints <= $num;

    # Pick random ones to return
    my @ret;
    while (@ret < $num) {
        my $i = int rand @ints;
        next unless $ints[$i];
        push @ret, $ints[$i];
        delete $ints[$i];
    }

    return join(',', @ret);
}

sub gender {
    my SixApart::AdEngine::Param::Person $self = shift;
    return $self->{gender};
}

1;
