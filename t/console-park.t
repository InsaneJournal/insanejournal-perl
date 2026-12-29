# -*-perl-*-
#
# The park console command: site admins can inspect or undo any parking;
# everyone else only the journals they can manage (their own account, or an
# asylum they maintain), defaulting to their own account. Undo always needs
# the console page's form token on the web.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";

package FakeU;
sub new  { my ($c, %a) = @_; bless { %a }, $c }
sub user { $_[0]{user} }
sub is_expunged { $_[0]{statusvis} && $_[0]{statusvis} eq 'X' }

package main;

require LJ::Console::Command::Park;

my %USERS = map { $_->{user} => $_ } (
    FakeU->new(userid => 1, user => 'ex_alice123'),   # remote, parked
    FakeU->new(userid => 2, user => 'ex_bob456'),     # someone else, parked
    FakeU->new(userid => 3, user => 'ex_asylum789'),  # asylum alice maintains
    FakeU->new(userid => 4, user => 'admin'),
    FakeU->new(userid => 5, user => 'asylum', statusvis => 'X', name => '[parked acct]'),
    FakeU->new(userid => 6, user => 'bob', statusvis => 'X', name => '[parked acct]'),
    FakeU->new(userid => 7, user => 'claimedold', statusvis => 'X', name => '[parked acct]'),
);
my %PARKED_JOURNAL = (5 => 'ex_asylum789', 6 => 'ex_bob456');
my $REMOTE;
my %ADMIN = (4 => 1);
my %MANAGES = ('1:3' => 1);
my @UNPARKED;
{
    no warnings qw(redefine once);
    *LJ::get_remote  = sub { $REMOTE };
    *LJ::load_user   = sub { $USERS{$_[0]} };
    *LJ::check_priv  = sub { my ($u, $p, $a) = @_;
                             $u && $ADMIN{$u->{userid}} && $p eq 'siteadmin' && $a eq 'users' };
    *LJ::can_manage  = sub { my ($r, $u) = @_;
                             $r->{userid} == $u->{userid} || $MANAGES{"$r->{userid}:$u->{userid}"} };
    *LJ::Purge::parked_from = sub { my ($c, $u) = @_; (my $o = $u->user) =~ s/^ex_|\d+$//g; $o };
    *LJ::Purge::parked_journal = sub { my ($c, $u) = @_;
                                       my $j = $PARKED_JOURNAL{$u->{userid}}; $j && $USERS{$j} };
    *LJ::Purge::unpark = sub { my ($c, $u, %o) = @_;
                               push @UNPARKED, [ $u->{userid}, $o{remote}{userid} ];
                               LJ::Purge->parked_from($u) };
}

sub run {
    my ($remote, $form_ok, @args) = @_;
    $REMOTE = $USERS{$remote};
    @UNPARKED = ();
    my $cmd = LJ::Console::Command::Park->new(command => 'park', args => [ @args ]);
    $cmd->{form_auth_ok} = $form_ok;
    ok($cmd->can_execute, "anyone may run park");
    $cmd->execute($cmd->args);
    my @r = $cmd->responses;
    return ($r[-1]->status, $r[-1]->text);
}

ok(!LJ::Console::Command::Park->requires_form_auth,
   "the command itself is tokenless; execute gates per target");

my ($st, $txt) = run('ex_alice123', 1, 'undo');
is($st, 'success', "owner undoes own parking with no username");
like($txt, qr/'ex_alice123' is 'alice' again/, "reply names both names");
is_deeply(\@UNPARKED, [[1, 1]], "unpark called on remote's own account");

($st) = run('ex_alice123', 1, 'undo', 'ex_alice123');
is($st, 'success', "owner may name their own ex_ account");

($st, $txt) = run('ex_alice123', 1, 'undo', 'ex_bob456');
is($st, 'error', "owner can't undo someone else's parking");
like($txt, qr/your own journal/, "refusal says why");
is_deeply(\@UNPARKED, [], "nothing unparked");

($st) = run('ex_alice123', 1, 'undo', 'ex_asylum789');
is($st, 'success', "maintainer undoes a parked asylum");

($st, $txt) = run('ex_alice123', 0, 'undo');
is($st, 'error', "self-service undo needs the form token");
is_deeply(\@UNPARKED, [], "nothing unparked without a token");

($st, $txt) = run('ex_alice123', 0, 'status');
is($st, 'success', "status needs no token");
like($txt, qr/'ex_alice123' is parked; its old name was 'alice'/, "status of own account");

($st) = run('ex_alice123', 1, 'status', 'ex_bob456');
is($st, 'error', "owner can't see another account's status");

($st) = run('admin', 1, 'undo', 'ex_bob456');
is($st, 'success', "site admin undoes any parking");
is_deeply(\@UNPARKED, [[2, 4]], "admin recorded as the remote");

($st) = run('admin', 0, 'undo', 'ex_bob456');
is($st, 'error', "admin path needs the form token");
is_deeply(\@UNPARKED, [], "nothing unparked");

($st, $txt) = run('ex_alice123', 1, 'undo', 'nosuchuser');
is($st, 'error', "unknown username");
like($txt, qr/Invalid username/, "unknown username reported");

($st, $txt) = run('ex_alice123', 1, 'status', 'asylum');
is($st, 'success', "maintainer looks up a parked asylum by its old name");
like($txt, qr/'asylum' is an unclaimed parked name; the journal is now 'ex_asylum789'/, "old name points at the ex_ name");

($st, $txt) = run('ex_alice123', 1, 'undo', 'asylum');
is($st, 'success', "maintainer undoes a parked asylum by its old name");
like($txt, qr/'ex_asylum789' is 'asylum' again/, "reply names the journal, not the placeholder");
is_deeply(\@UNPARKED, [[3, 1]], "unpark called on the asylum, not the placeholder");

($st) = run('ex_alice123', 1, 'undo', 'bob');
is($st, 'error', "old name of someone else's journal is refused");
is_deeply(\@UNPARKED, [], "nothing unparked");

($st, $txt) = run('ex_bob456', 1, 'status', 'bob');
is($st, 'success', "owner looks up their parked journal by its old name");
like($txt, qr/the journal is now 'ex_bob456'/, "old name points at the owner's ex_ name");

($st, $txt) = run('ex_bob456', 1, 'undo', 'bob');
is($st, 'success', "owner undoes their parked journal by its old name");
like($txt, qr/'ex_bob456' is 'bob' again/, "reply names the journal, not the placeholder");
is_deeply(\@UNPARKED, [[2, 2]], "unpark called on the journal, not the placeholder");

($st) = run('ex_bob456', 1, 'undo', 'ex_bob456');
is($st, 'success', "owner undoes their parked journal by its ex_ name");
is_deeply(\@UNPARKED, [[2, 2]], "unpark called on the journal");

($st) = run('ex_bob456', 0, 'undo', 'bob');
is($st, 'error', "old-name undo still needs the form token");
is_deeply(\@UNPARKED, [], "nothing unparked");

($st) = run('admin', 1, 'undo', 'bob');
is($st, 'success', "admin undoes a parked journal by its old name");
is_deeply(\@UNPARKED, [[2, 4]], "unpark called on the journal as the admin");

($st, $txt) = run('admin', 1, 'status', 'claimedold');
like($txt, qr/'claimedold' is an unclaimed parked name\.$/, "admin sees a placeholder with no restorable journal");
($st, $txt) = run('admin', 1, 'undo', 'claimedold');
is($st, 'error', "undo on a placeholder with no restorable journal is refused");

($st) = run('ex_alice123', 1, 'undo', 'a', 'b');
is($st, 'error', "too many arguments");

($st) = run('ex_alice123', 1, 'delete');
is($st, 'error', "unknown action");
