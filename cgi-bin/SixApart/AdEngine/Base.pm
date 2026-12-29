
package SixApart::AdEngine::Base;
use strict;
use warnings;
use fields;

sub new {
    my $class = shift;
    my SixApart::AdEngine::Base $self = fields::new($class);
    my %params = @_;
    foreach my $key (keys %params) {
        my $method = "set_$key";
        if ($self->can($method)) {
            $self->$method($params{$key});
        } else {
            $self->{$key} = $params{$key};
        }
        my $verify_method = "verify_$key";
        if ($self->can($verify_method)) {
            $self->$verify_method();
        } else {
            $self->_verify_key($key);
        }
    }
    $self->init();
    return $self;
}

sub init {

}

# <LJFUNC>
# name: ejs
# class: text
# des: Escapes a string value before it can be put in JavaScript.
# args: string
# des-string: string to be escaped
# returns: string escaped.
# </LJFUNC>
sub ejs {
    my $self = shift;
    my $a = $_[0];
    $a =~ s/[\"\'\\]/\\$&/g;
    $a =~ s/\r?\n/\\n/gs;
    $a =~ s/\r//gs;
    return $a;
}

# given a string, makes it into a string you can put into javascript,
# including protecting against closing </script> tags in the entry.
# does the double quotes for ya.

sub ejs_string {
    my $self = shift;
    my $str = $self->ejs($_[0]);
    $str =~ s!</script!</scri\" + \"pt!g;
    return "\"" . $str . "\"";
}

sub verify {
    my $self = shift;
    foreach my $key (keys %$self) {
        next unless defined $self->{$key};
        $self->_verify_method($key);
    }
}


sub _verify_method {
    my $self = shift;
    my $key  = shift;
    my $verify_method = "verify_$key";
    if ($self->can($verify_method)) {
        $self->$verify_method();
    } else {
        $self->_verify_key($key);
    }
}

sub _verify_key {
    my $self = shift;
    my $key  = shift;

    if ($self->{$key} =~/\W/) {
        $self->has_unsafe($key);
    }

}

sub has_unsafe {
    my $self = shift;
    my $key  = shift;
    Carp::croak "Key $key in object '@{[ref($self)]}' contains unsafe values '$self->{$key}'";
}

1;
