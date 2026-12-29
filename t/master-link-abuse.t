# -*-perl-*-
#
# The abuse limits on adding a journal, as rules rather than as prose.
#
# The shape of the problem: this form is reachable by anyone, acts on a journal
# they may have nothing to do with, and sends mail about it. Each rule below
# closes a way to reach someone who does not want reaching.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;
require LJ::MasterAccount::Login;

$LJ::MASTER_DECLINE_MEMORY = 90*24*60*60;
# ljdefaults is not loaded here, and an undef limit makes `0 >= undef` true,
# which reads as a rate-limit refusal for reasons unrelated to this test.
$LJ::MASTER_LINK_MAX_PER_TARGET_DAY   = 3;
$LJ::MASTER_LINK_MAX_ATTEMPTS_PER_DAY = 60;
$LJ::MASTER_LINK_EMAIL_GUARD          = 14*24*60*60;

package FakeU;
sub new { bless { userid=>$_[1] }, $_[0] }
sub userid { $_[0]{userid} }
sub user { "j".$_[0]{userid} }
sub journaltype { 'P' }
sub is_visible { 1 }
package FakeDBH;
sub new { my ($c,%o)=@_; bless { %o, queries=>[] }, $c }
sub err { 0 }
sub do { 1 }
sub selectrow_hashref { undef }
sub selectrow_array {
    my ($s,$sql)=@_;
    push @{$s->{queries}}, $sql;
    return ($s->{optout} ? 1 : undef)   if $sql =~ /master_link_optout/;
    return ($s->{declined} ? 1 : undef) if $sql =~ /link_declined/;
    return ($s->{attempts} || 0)        if $sql =~ /link_attempt/;
    return 0;
}
package main;

our ($FAKE, $ACCT);
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh                = sub { $FAKE };
    *LJ::MasterAccount::load    = sub { $ACCT };
    *LJ::MasterAccount::has_identity = sub { 1 };
    *LJ::MasterAccount::Link::last_email_change = sub { undef };
    *LJ::MasterAccount::Login::log_event = sub { 1 };
}
sub may {
    my %o = @_;
    $FAKE = FakeDBH->new(%o);
    $ACCT = { masterid=>5, email_status=>($o{email_status} || 'A') };
    return LJ::MasterAccount::Link->may_initiate(5, FakeU->new(90));
}

note("a keyring cannot send mail from an address nobody has verified");
{
    # The keyring's address is rendered, masked, into a message to someone who
    # did not ask for it. Unverified, that string is attacker-chosen -- and
    # masking keeps enough shape to make a chosen address recognisable.
    my ($ok, $why) = may(email_status => 'N');
    ok(!$ok, "refused");
    is($why, 'unverified', "and says so, to its own owner, who can fix it");
}

note("signing in with a provider does not substitute for verifying the address");
{
    # A provider proves the provider account, not whatever address was typed
    # into the create form beside it.
    my ($ok, $why) = may(email_status => 'N');
    is($why, 'unverified', "has_identity does not open this door");

    # The page has to say the same thing, or a provider keyring sees no
    # warning and then a refusal telling it to do what it already did.
    my $page = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/link.bml" or die $!; <$fh> };
    my ($cond) = $page =~ /unless \((\$acct->\{email_status\}[^\n]*?)\)\s*\{\s*\$body \.= "<\?warningbar \$ML\{'\.warn\.unverified'\}/;
    ok($cond, "found the link page's unverified warning");
    unlike($cond // '', qr/has_identity/, "and a provider sign-in does not suppress it");
    my $text = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/link.bml.text" or die $!; <$fh> };
    unlike($text, qr/^\.(warn|error)\.unverified=.*(provider|Google|Apple|Microsoft)/m,
           "nor does its copy offer a provider as the way through");
}

note("a journal that said no is not asked again");
{
    my ($ok, $why) = may(declined => 1);
    ok(!$ok, "refused");
    is($why, 'cannot', "with the same answer every unavailable journal gives");
}

note("a journal that opted out is never asked at all");
{
    my ($ok, $why) = may(optout => 1);
    ok(!$ok, "refused");
    is($why, 'cannot', "indistinguishable from any other refusal");
}

note("the refusal is lifted only on the journal's own password");
{
    # The decline page sets it with no credential -- whoever holds the mail
    # is exactly who should be able to refuse -- so lifting it has to prove
    # ownership, or the block would be removable by the person it blocks.
    no warnings 'once','redefine';
    my @cleared; my $pw_ok = 0;
    local *LJ::auth_okay = sub { $pw_ok };
    local *LJ::MasterAccount::Link::set_optout = sub { push @cleared, [ $_[1], $_[2] ]; 1 };
    $FAKE = FakeDBH->new(optout => 1);
    my $u = FakeU->new(90);

    my ($ok, $why) = LJ::MasterAccount::Link->allow_requests(u => $u, password => 'wrong');
    ok(!$ok, "wrong password: refused"); is($why, 'badpassword', "and says so only to the journal's own owner-to-be");
    is(scalar @cleared, 0, "nothing lifted");

    $pw_ok = 1;
    ($ok) = LJ::MasterAccount::Link->allow_requests(u => $u, password => 'right');
    ok($ok, "right password: lifted");
    is_deeply(\@cleared, [ [ 90, 0 ] ], "the refusal for that journal is cleared");

    ($ok) = LJ::MasterAccount::Link->allow_requests(password => 'right');
    ok(!$ok, "no journal: refused");
}

note("probing is bounded even when no link is ever made");
{
    # Counting only successes would let a keyring keep asking for free and
    # read the answers.
    my ($ok, $why) = may(attempts => 60);
    ok(!$ok, "refused once the attempt budget is gone");
    is($why, 'cannot', "uniformly");

    my ($ok2) = may(attempts => 3);
    ok($ok2, "and an ordinary number of attempts is fine");
}

note("every refusal a stranger can reach gives the same answer");
{
    # The one exception is the caller's OWN daily limit, which is about them
    # and tells an attacker nothing about the target.
    my $src = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $src =~ /\nsub may_initiate \{(.*?)\n\}/s;
    ok($fn, "found may_initiate");
    unlike($fn, qr/'targetratelimit'/,
           "the per-target cap no longer reports another user's activity");
    for my $leak (qw(nouser)) {
        unlike($fn, qr/'\Q$leak\E'/, "no '$leak' answer distinguishes a target");
    }
}

note("the opt-out is keyring state, not a shared userprop");
{
    # userproplist is a journal-side table; this belongs to the feature and
    # lives beside the links and declines it governs.
    my $src = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    like($src, qr/master_link_optout/, "stored in the keyring database");
    my ($fn) = $src =~ /\nsub optout_set \{(.*?)\n\}/s;
    like($fn, qr/WHERE userid=\?/, "and keyed on the journal alone");
}

note("checking whether a journal MAY be added does not count as trying to");
{
    # may_initiate also answers "show this as a candidate", twice per candidate
    # on every view of the add page. If it recorded attempts itself, a handful
    # of page views would lock the owner out for a day. The predicate must not
    # change its own answer.
    no warnings 'once','redefine';
    my @logged;
    local *LJ::MasterAccount::Login::log_event = sub { my (undef,%a)=@_; push @logged, $a{action}; 1 };
    my ($ok) = may(attempts => 0);
    ok($ok, "eligible");
    ok(!(grep { $_ eq 'link_attempt' } @logged), "and no attempt was recorded by asking");

    # but the action itself does record one, before anything else
    my $src = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($init) = $src =~ /\nsub initiate \{(.*?)may_initiate/s;
    like($init, qr/_record_attempt/, "initiate records the attempt");
    my ($inst) = $src =~ /\nsub link_instant \{(.*?)instant_eligible/s;
    like($inst, qr/_record_attempt/, "link_instant records the attempt");
    my ($pred) = $src =~ /\nsub may_initiate \{(.*?)\n\}/s;
    unlike($pred, qr/action => 'link_attempt'/, "may_initiate records nothing");
}

