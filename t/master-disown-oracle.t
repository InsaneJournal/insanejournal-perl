# -*-perl-*-
#
# disown.bml takes a journal name and that journal's password, with no session,
# and gives one answer whatever went wrong. The answer is not the only signal,
# though: if the link is looked up first, an unlinked journal returns before
# the password hash and a linked one after it, and the time difference says
# which journals are on a keyring. So the password must be checked first, the
# same work for every journal.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;

our ($LINKED, @EVENTS);
{
    package FakeDBH;
    sub new { bless {}, shift }
    sub selectrow_hashref { push @main::EVENTS, 'link_lookup';
                            $main::LINKED ? { masterid => 5, status => 'A', timelockout => 1 } : undef }
    sub do { 1 }
    sub err { 0 }
}
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled        = sub { 1 };
    *LJ::MasterAccount::Link::_db      = sub { FakeDBH->new };
    *LJ::auth_okay                     = sub { push @EVENTS, 'password'; 0 };
}
my $u = bless { userid => 42 }, 'FakeUser';
sub FakeUser::userid { $_[0]{userid} }

foreach my $linked (0, 1) {
    local $LINKED = $linked;
    local @EVENTS;
    my $what = $linked ? "linked" : "unlinked";
    my ($ok, $why) = LJ::MasterAccount::Link->unlink_journal(
        u => $u, route => 'journal', password => 'wrong');
    ok(!$ok, "$what journal, wrong password: refused");
    is($why, 'badpassword', "$what: the same reason either way");
    is_deeply(\@EVENTS, ['password'], "$what: the password is checked and nothing about the link is read");
}
