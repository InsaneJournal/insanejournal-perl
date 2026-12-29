package LJ::CSS::Cleaner;

use strict;
use warnings;
no warnings 'redefine';

use base 'CSS::Cleaner';

sub new {
    my $class = shift;
    return $class->SUPER::new( @_,
        pre_hook => sub {
            my $rref = shift;

            # Strip CSS comments from the VALIDATION copy (this hook only sees
            # the scratch string the cleaner inspects; the original style is
            # what's returned on success, and browsers ignore comments at
            # render time). Doing this here:
            #   * stops comments from smuggling a keyword past the scanner by
            #     splitting it — expr/**/ession, @/**/import — since the
            #     comment is gone before any phrase/@-rule check runs; and
            #   * stops legitimate comment TEXT from false-positiving those
            #     checks. Layout authors label sections with comments like
            #     /* ===== COLORS ===== */ and may write words such as
            #     "this"/"expression" inside a label; without this the whole
            #     inline style was blanked.
            $$rref =~ s!/\*.*?\*/!!sg;

            $$rref =~ s/comment-bake-cookie/CLEANED/g;
            return;
        },
    );
}

1;
