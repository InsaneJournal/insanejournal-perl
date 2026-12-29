package LJ::Event::UserNewComment;
use strict;
use Scalar::Util qw(blessed);
use Class::Autouse qw(LJ::Comment);
use Carp qw(croak);
use base 'LJ::Event';

sub new {
    my ($class, $comment) = @_;
    croak 'Not an LJ::Comment' unless blessed $comment && $comment->isa("LJ::Comment");
    return $class->SUPER::new($comment->poster,
                              $comment->journal->{userid}, $comment->jtalkid);
}

sub is_common { 0 }

# Per new(): u is the comment's poster, arg1 the journalid it landed in,
# arg2 the jtalkid.  There is no ->journal on LJ::Event, so everything
# below goes through the journalu we load here.
sub journalu {
    my $self = shift;
    return LJ::load_userid($self->arg1);
}

sub comment {
    my $self = shift;
    my $journalu = $self->journalu or return undef;
    my $jtalkid  = $self->arg2     or return undef;  # ->new croaks on a false one
    return LJ::Comment->new($journalu, jtalkid => $jtalkid);
}

# "track this user's comments" must not pierce the ban hiding.  There was
# no filter at all here before (base class matches everything the
# subscription selected), so this is also the only gate.
sub matches_filter {
    my ($self, $subscr) = @_;

    my $journalu = $self->journalu;
    my $comment  = $self->comment;
    my $entry    = $comment ? $comment->entry : undef;   # undef if invalid

    return 0 if $subscr->owner->suppress_notify_about($journalu, $journalu,
                                                      ($entry ? $entry->poster : ()),
                                                      $self->u);

    return 1;
}

# when was this comment left?
sub eventtime_unix {
    my $self = shift;
    my $cmt = $self->comment;
    return $cmt ? $cmt->unixtime : $self->SUPER::eventtime_unix;
}

1;
