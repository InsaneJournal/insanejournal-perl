# -*-perl-*-
#
# Suppression by inbox (LJ::Mail::Suppression). What this pins:
#
#   a hard bounce, complaint, manual block or escalated soft bounce on one
#   spelling of an inbox stops mail to every spelling, but only at providers
#   that deliver name+tag to name's inbox;
#
#   a send the mail API refused, a deferral and an expired entry stay with the
#   address they are on;
#
#   adding or removing an entry takes effect for the other spellings at once,
#   and removing one clears the whole inbox;
#
#   a hard bounce marks every account on the inbox unvalidated.

use strict;
use Test::More 'no_plan';
use File::Basename ();

BEGIN {
    $ENV{LJHOME} ||= File::Basename::dirname(__FILE__) . "/..";
    $INC{"$ENV{LJHOME}/cgi-bin/ljlib.pl"} = 1;
}
use lib "$ENV{LJHOME}/cgi-bin";

my (%SUPP, @EMAIL, %MEM, %FLIPPED, @AUDIT, @SES);

{
    package LJ::MemCache;
    sub get { $MEM{ $_[0] } }
    sub set { $MEM{ $_[0] } = $_[1] }
    sub delete { delete $MEM{ ref $_[0] ? $_[0][1] : $_[0] } }
}
{
    package LJ;
    sub update_user { $FLIPPED{$_} = $_[1]{status} foreach @{ $_[0] } }
    sub statushistory_add { push @AUDIT, [ @_[0, 2] ] }
    sub disconnect_dbs { }
}

# A two-table stand-in: email_suppression as a hash, email as a list.
{
    package TableDBH;
    sub new { bless {}, shift }
    sub ping { 1 }
    sub errstr { '' }
    sub _like {
        my ($val, $pat) = @_;
        my $re = '';
        while ($pat =~ /\G(?:\\(.)|(%)|(_)|(.))/gs) {
            $re .= defined $1 ? quotemeta $1 : $2 ? '.*' : defined $3 ? '.' : quotemeta $4;
        }
        return $val =~ /\A$re\z/is;
    }
    sub selectrow_hashref {
        my ($s, $sql, undef, $a) = @_;
        return $SUPP{$a} ? { %{ $SUPP{$a} } } : undef;
    }
    sub selectall_arrayref {
        my ($s, $sql, $attr, @b) = @_;
        if ($sql =~ /FROM email_suppression/) {
            return [ map { +{ %$_ } } grep { my $r = $_; grep { _like($r->{address}, $_) } @b }
                     map { $SUPP{$_} } sort keys %SUPP ];
        }
        my $n = () = $sql =~ /IN \(([?,]+)\)/ ? $1 =~ /\?/g : ();
        my @in = splice(@b, 0, $n);
        return [ map { [@$_] } grep { my $r = $_; (grep { lc $_ eq lc $r->[1] } @in)
                                       || (grep { _like($r->[1], $_) } @b) } @EMAIL ];
    }
    sub selectcol_arrayref {
        my ($s, $sql, undef, $a) = @_;
        return [ map { $_->[0] } grep { lc $_->[1] eq lc $a } @EMAIL ] if $sql =~ /FROM email /;
        return [ split /,/, $1 ] if $sql =~ /userid IN \(([\d,]+)\)/;
        return [];
    }
    sub do {
        my ($s, $sql, undef, @b) = @_;
        return delete $SUPP{ $b[-1] } ? 1 : '0E0' if $sql =~ /^DELETE/;
        return 1;
    }
    sub prepare { bless {}, 'TableSth' }

    package TableSth;
    sub execute {
        my ($s, @b) = @_;
        $s->{fresh} = !$SUPP{ $b[0] };
        my %r;
        @r{qw(address reason bounce_type source added_at last_seen expires_at hits defer_until notes evidence)} = @b;
        $SUPP{ $b[0] } = \%r;
        return 1;
    }
    sub rows { $_[0]{fresh} ? 1 : 2 }
    sub errstr { '' }
}

my $DBH = TableDBH->new;
{
    no warnings 'once';
    *LJ::get_db_writer = sub { $DBH };
    *LJ::get_db_reader = sub { $DBH };
}
require LJ::Mail::Suppression;
{
    no warnings 'redefine';
    *LJ::Mail::Suppression::_delete_from_ses_suppression_list = sub { push @SES, $_[0]; ('removed', undef) };
}
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /^LJ::Mail::Suppression:/ };

my $S = 'LJ::Mail::Suppression';
my $supp  = \&LJ::Mail::Suppression::is_suppressed;
my $add   = \&LJ::Mail::Suppression::add_suppression;
my $reset = sub { (%SUPP, %MEM, %FLIPPED) = (); @AUDIT = @SES = @EMAIL = () };
my @hard  = (reason => 'bounce_permanent', source => 'ses', bounce_type => 'Permanent/General');

# --- which spellings an entry covers ---------------------------------------

$add->('Jo.Smith+one@gmail.com', @hard);
ok($supp->('jo.smith+one@gmail.com'), 'the bounced address');
ok($supp->('josmith@gmail.com'), 'the plain address of the inbox');
ok($supp->('Jos.mith+two@googlemail.com'), 'another tag, dots and gmail domain');
ok(!$supp->('josmithe@gmail.com'), 'a longer name is another inbox');
ok(!$supp->('josmith@outlook.com'), 'so is the same name elsewhere');

$reset->();
$add->('bob_x+a@outlook.com', @hard);
ok($supp->('bob_x@outlook.com'), 'other +tag providers match by inbox');
ok(!$supp->('bobyx@outlook.com'), 'an underscore is not a wildcard');
ok(!$supp->('bob_xy+a@outlook.com'), 'a longer name is not matched');
ok(!$supp->('b.ob_x@outlook.com'), 'dots only fold at Gmail');

$reset->();
$add->('b.ob-x+a@proton.me', @hard);
ok($supp->('bob_x@proton.me'), 'Proton punctuation is ignored');
ok(!$supp->('bobxy@proton.me'), 'but not letters');

$reset->();
$add->('bob+a@example.org', @hard);
ok($supp->('bob+a@example.org'), 'elsewhere the bounced address is suppressed');
ok(!$supp->('bob@example.org'), 'but the plain one may work');
$add->('bob@yahoo.com', @hard);
ok(!$supp->('bob+a@yahoo.com'), 'Yahoo addresses stand alone');

$reset->();
$add->('victim@gmail.com', @hard);
ok(!$supp->('victim+x,attacker@gmail.com'), 'a malformed address is not folded into an inbox');

# --- which entries cover the inbox -----------------------------------------

foreach my $reason (qw(complaint manual)) {
    $reset->();
    $add->('jo+a@gmail.com', reason => $reason, source => $reason eq 'manual' ? 'manual' : 'ses');
    ok($supp->('jo+b@gmail.com'), "$reason covers the inbox");
}

$reset->();
$add->('jo+a@gmail.com', reason => 'bounce_permanent', source => 'ses', bounce_type => 'SES-MessageRejected');
ok($supp->('jo+a@gmail.com'), 'a refused send suppresses its address');
ok(!$supp->('jo+b@gmail.com'), 'but not the inbox');

$reset->();
my @soft = (reason => 'bounce_transient', source => 'ses', bounce_type => 'Transient/General');
$add->('jo+a@gmail.com', @soft) for 1 .. 4;
is(($S->can('suppression_state')->('jo+a@gmail.com'))[0], 'defer', 'soft bounces defer the address');
is(($S->can('suppression_state')->('jo+b@gmail.com'))[0], '', 'and leave other spellings alone');
$add->('jo+a@gmail.com', @soft);
ok($supp->('jo+b@gmail.com'), 'the fifth one stops mail to the inbox');
$SUPP{'jo+a@gmail.com'}{expires_at} = time() - 1;
%MEM = ();
ok(!$supp->('jo+b@gmail.com'), 'until it expires');

# --- cache -----------------------------------------------------------------

$reset->();
ok(!$supp->('jo+b@gmail.com'), 'clean, and cached as clean');
$add->('jo+a@gmail.com', @hard);
ok($supp->('jo+b@gmail.com'), 'a new bounce reaches a spelling cached as clean');
$add->('jo+c@gmail.com', reason => 'complaint', source => 'ses');
is(LJ::Mail::Suppression::remove_suppression('jo+b@gmail.com', \my $ses), 2, 'removal clears every entry of the inbox');
is($ses, 'removed', 'one status when all agree');
is_deeply([ sort @SES ], [ map { "jo+$_\@gmail.com" } qw(a b c) ], 'and each one at SES');
ok(!$supp->("jo+$_\@gmail.com"), "jo+$_ gets mail again") for qw(a b c);

# --- explaining and marking accounts ---------------------------------------

$reset->();
@EMAIL = ([ 1, 'jo+a@gmail.com' ], [ 2, 'jo+b@gmail.com' ], [ 3, 'jo@gmail.com' ],
          [ 4, 'joe@gmail.com' ], [ 5, 'jo@yahoo.com' ]);
is($S->can('effective_suppression')->('jo@gmail.com'), undef, 'nothing to explain');
$add->('jo+a@gmail.com', @hard);
is($S->can('effective_suppression')->('jo@gmail.com')->{address}, 'jo+a@gmail.com', 'names the entry responsible');
is_deeply([ sort keys %FLIPPED ], [ 1, 2, 3 ], 'every account on the inbox is marked unvalidated');
is_deeply([ sort map { $_->[0] } @AUDIT ], [ 1, 2, 3 ], 'and has it in its history');

$reset->();
@EMAIL = ([ 1, 'jo.smith@gmail.com' ], [ 2, 'j.osmith+b@gmail.com' ], [ 3, 'jo.smithe@gmail.com' ]);
$add->('josmith@gmail.com', @hard);
is_deeply([ sort keys %FLIPPED ], [ 1, 2 ], 'dotted spellings included');

$reset->();
@EMAIL = ([ 1, 'jo+a@example.org' ], [ 2, 'jo+b@example.org' ]);
$add->('jo+a@example.org', @hard);
is_deeply([ keys %FLIPPED ], [1], 'elsewhere only accounts on that exact address');
