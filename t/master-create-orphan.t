# -*-perl-*-
#
# Creating a keyring must not be able to leave debris behind.
#
# master_account is written before the credential and the address is UNIQUE,
# so a failure in between would leave a row that nothing could open and that
# held the address against its own owner: they would be told the address
# already had a keyring, and could neither sign in to it nor delete it. So
# creation takes its row with it when it gives up, does not re-read the row it
# just wrote, and releases an address held by debris before claiming it.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Login;

package FakeDBH;
sub new {
    my ($c, %o) = @_;
    bless { accounts => $o{accounts} || {}, password => $o{password} || {},
            identity => $o{identity} || {}, passkey => $o{passkey} || {},
            link => $o{link} || {}, next => $o{next} || 100,
            deleted => [], err => 0, readfail => 0 }, $c;
}
sub err { $_[0]{err} }
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    if ($sql =~ /SELECT masterid FROM master_account WHERE email=\?/) {
        my ($mid) = grep { $s->{accounts}{$_}{email} eq $a[0]
                        && $s->{accounts}{$_}{status} eq 'A'
                        && $s->{accounts}{$_}{email_status} ne 'A' } keys %{ $s->{accounts} };
        return $mid;
    }
    return $s->{password}{$a[0]} ? 1 : undef if $sql =~ /FROM master_password .*password <> ''/;
    return $s->{identity}{$a[0]} ? 1 : undef if $sql =~ /FROM master_identity/;
    return $s->{passkey}{$a[0]}  ? 1 : undef if $sql =~ /FROM master_passkey/;
    return $s->{link}{$a[0]}     ? 1 : undef if $sql =~ /FROM master_link/;
    return undef;
}
sub selectrow_hashref {
    my ($s, $sql, undef, @a) = @_;
    # a read-back that fails; create() must not depend on one
    return undef if $s->{readfail};
    my $r = $s->{accounts}{$a[0]};
    return $r ? { %$r, masterid => $a[0] } : undef;
}
sub do {
    my ($s, $sql, undef, @a) = @_;
    if ($sql =~ /^INSERT INTO master_account/) {
        my ($email) = @a;
        if (grep { $_->{email} eq $email } values %{ $s->{accounts} }) { $s->{err} = 1; return 0 }
        my $mid = $s->{next}++;
        $s->{accounts}{$mid} = { email => $email, email_status => $a[1], status => $a[2],
                                 display_name => $a[3], timecreate => $a[4], twofa_mode => $a[5] };
        $s->{mysql_insertid} = $mid;
        return 1;
    }
    if ($sql =~ /^DELETE FROM master_account WHERE masterid=\? AND status='A'/) {
        my $mid = $a[0];
        return 0 unless $s->{accounts}{$mid};
        return 0 if $s->{password}{$mid} || $s->{identity}{$mid} || $s->{passkey}{$mid} || $s->{link}{$mid};
        delete $s->{accounts}{$mid}; push @{ $s->{deleted} }, $mid; return 1;
    }
    if ($sql =~ /^DELETE FROM master_account WHERE masterid=\?$/) {
        delete $s->{accounts}{$a[0]}; push @{ $s->{deleted} }, $a[0]; return 1;
    }
    return 1;
}
package main;

our ($FAKE, $SETPW_OK, @LOGGED, %CACHE);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh = sub { $FAKE };
    *LJ::MasterAccount::set_password = sub { $SETPW_OK };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %e) = @_; push @LOGGED, \%e; 1 };
    *LJ::MemCache::get = sub { $CACHE{$_[0]} };
    *LJ::MemCache::set = sub { $CACHE{$_[0]} = $_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $CACHE{$_[0]}; 1 };
}
my $M = 'LJ::MasterAccount';
sub reset_world { my %o = @_; $FAKE = FakeDBH->new(%o); $SETPW_OK = 1; @LOGGED = (); %CACHE = () }

note("an ordinary creation still works, and does not read the row back");
{
    reset_world();
    $FAKE->{readfail} = 1;    # any read-back at all would fail the test
    my $acct = $M->create(email => 'a@b.test', password => 'hunter2much');
    ok($acct, "created despite a reader that cannot answer");
    is($acct->{email}, 'a@b.test', "with the address");
    is($acct->{email_status}, 'N', "unconfirmed");
    is($acct->{status}, 'A', "and active");
    ok($acct->{masterid}, "and an id");
    ok($acct->{timecreate}, "and a creation time");
    is_deeply([ sort keys %$acct ],
              [ sort qw(masterid email email_status status display_name timecreate timeactive twofa_mode) ],
              "the same shape load() returns, so callers cannot tell the difference");
}

note("a failure after the insert takes the row with it");
{
    reset_world();
    $SETPW_OK = 0;
    my $acct = $M->create(email => 'c@d.test', password => 'hunter2much');
    ok(!$acct, "creation reports failure");
    is(scalar keys %{ $FAKE->{accounts} }, 0, "and leaves no row holding the address");
    is(scalar @{ $FAKE->{deleted} }, 1, "the row it wrote was deleted");

    # the address is free, so the owner's next attempt succeeds
    $SETPW_OK = 1;
    ok($M->create(email => 'c@d.test', password => 'hunter2much'), "so trying again works");
}

note("an address held by an unusable keyring is released to whoever claims it next");
{
    reset_world(accounts => { 50 => { email => 'stuck@e.test', email_status => 'N', status => 'A' } });
    ok($M->release_unusable('stuck@e.test'), "the debris is recognised");
    reset_world(accounts => { 50 => { email => 'stuck@e.test', email_status => 'N', status => 'A' } });
    my $acct = $M->create(email => 'stuck@e.test', password => 'hunter2much');
    ok($acct, "and the address can be claimed again");
    isnt($acct->{masterid}, 50, "under a new keyring");
    ok(!$FAKE->{accounts}{50}, "the old row is gone");
    my ($log) = grep { $_->{action} eq 'create_reclaim' } @LOGGED;
    ok($log, "the reclaim is logged");
    like($log->{detail}, qr/\b50\b/, "naming what it replaced");
}

note("a keyring with anyone on the other end of it is NEVER released");
{
    for my $case ( [ 'password', 'a stored password' ], [ 'identity', 'a linked provider' ],
                   [ 'passkey',  'a passkey' ],         [ 'link',     'a journal' ] ) {
        my ($what, $desc) = @$case;
        reset_world(accounts => { 50 => { email => 'held@e.test', email_status => 'N', status => 'A' } },
                    $what => { 50 => 1 });
        ok(!$M->release_unusable('held@e.test'), "not released with $desc");
        ok($FAKE->{accounts}{50}, "the row survives");
    }

    reset_world(accounts => { 50 => { email => 'held@e.test', email_status => 'A', status => 'A' } });
    ok(!$M->release_unusable('held@e.test'), "not released once the address is confirmed");
    ok($FAKE->{accounts}{50}, "the row survives");

    reset_world(accounts => { 50 => { email => 'held@e.test', email_status => 'N', status => 'D' } });
    ok(!$M->release_unusable('held@e.test'), "and a deleted keyring is not this mechanism's business");
}

note("a held address still refuses a second keyring");
{
    reset_world(accounts => { 50 => { email => 'real@e.test', email_status => 'A', status => 'A' } },
                password => { 50 => 1 });
    ok(!$M->create(email => 'real@e.test', password => 'hunter2much'), "creation is refused");
    ok($FAKE->{accounts}{50}, "and the existing keyring is untouched");
}

note("the guard clauses are all in the DELETE too, not only in the check");
{
    my $src = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount.pm" or die $!; <$fh> };
    my ($fn) = $src =~ /\nsub release_unusable \{(.*?)\n\}/s;
    my ($del) = $fn =~ /(DELETE FROM master_account.*?)\",\s*\n\s*undef/s;
    ok($del, "found the delete");
    like($del, qr/status='A'/, "status is in the predicate");
    like($del, qr/email_status <> 'A'/, "so is the confirmation");
    like($del, qr/master_password/, "and the password");
    like($del, qr/master_identity/, "and the identity");
    like($del, qr/master_passkey/,  "and the passkey");
    like($del, qr/master_link/,     "and the journals");
}

1;
