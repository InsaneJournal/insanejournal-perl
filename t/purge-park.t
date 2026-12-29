# -*-perl-*-
#
# Parking inactive journals (LJ::Purge). What this pins:
#
#   only free accounts can be parked, and only current caps count;
#
#   one inbox is one mailbox however its address is spelled (+tags, Gmail
#   dots, googlemail.com), so it gets one notice;
#
#   parking names never pass the 15-character username limit, even after the
#   3-digit form runs out;
#
#   tiers: 10+ years idle parks at once only where login history reaches back
#   that far; anything else idle 2+ years gets a notice if it has a validated
#   address and is undeliverable if not;
#
#   park() collects inbound rename forwards before renaming (they are found by
#   the current name), repoints them at the parking name, and leaves a purged
#   placeholder on the old name; unpark() refuses once the name is claimed,
#   or when the placeholder on it belongs to a different parking; those
#   forwards give up their names once the journal has been parked two weeks;
#
#   a failure part-way through park() puts everything back, and a database
#   error while gathering activity dies instead of reading as "idle";
#
#   keyring sign-ins count as activity, and a cluster4 maintainer makes an
#   asylum's login history incomplete;
#
#   site accounts (system, ex_ names, configured names), names carrying a
#   site mail alias, and privilege holders are never parked;
#
#   rename_username matches the user row by userid and old name, and undoes
#   the tables it already changed if a later one fails.

use strict;
use Test::More 'no_plan';
use File::Basename ();
use Time::Local ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
BEGIN {
    $ENV{LJHOME} ||= File::Basename::dirname(__FILE__) . "/..";
    $INC{"$ENV{LJHOME}/cgi-bin/ljlib.pl"} = 1;
}
require LJ::Purge;

# The name-freed notification goes through the event system, which isn't
# loaded here; record what would be fired instead.
my @FIRED;
{
    no warnings qw(redefine once);
    *LJ::Purge::_fire_freed = sub { push @FIRED, [ @_[1, 2] ] };
}

my $P = 'LJ::Purge';
my $YEAR = $LJ::Purge::SECONDS_PER_YEAR;

# --- caps ------------------------------------------------------------------

ok($P->is_free_caps(0), "no caps is free");
ok($P->is_free_caps(1), "New Patient only is free");
ok($P->is_free_caps(1 | 1<<5 | 1<<10), "unassigned bits don't protect");
foreach my $bit (1, 2, 3, 4, 6, 7, 8, 9, 11, 12) {
    ok(!$P->is_free_caps(1 | 1<<$bit), "cap bit $bit protects");
}
is($LJ::Purge::PROTECTED_CAPS, 7134, "protected mask");

# --- mailbox key -----------------------------------------------------------

is($P->mailbox_key('Name+RP1@Example.com'), 'name@example.com', '+tag and case dropped');
is($P->mailbox_key('name+rp2@example.com'), 'name@example.com', 'second tag, same box');
is($P->mailbox_key('first.last+x@gmail.com'), 'firstlast@gmail.com', 'gmail dots dropped');
is($P->mailbox_key('First.Last@googlemail.com'), 'firstlast@gmail.com', 'googlemail is gmail');
is($P->mailbox_key('first.last@example.com'), 'first.last@example.com', 'dots kept elsewhere');
is($P->mailbox_key('  a@b.org '), 'a@b.org', 'whitespace trimmed');
is($P->mailbox_key('+tag@example.com'), undef, 'nothing before the tag');
is($P->mailbox_key('no-at-sign'), undef, 'not an address');
is($P->mailbox_key('trailing@'), undef, 'no domain');
is($P->mailbox_key(undef), undef, 'undef');

# --- parking names ---------------------------------------------------------

{
    my @names = $P->parking_name_candidates('abcdefghijklmno', tries => 5, rand => sub { $_[0] - 1 });
    is(scalar(@names), 10, 'both forms offered');
    is($names[0], 'ex_abcdefghi998', '9-letter stem, 3 digits');
    is($names[-1], 'ex_abcdefgh9999', '8-letter stem, 4 digits');
    ok(!(grep { length($_) > 15 } @names), 'never longer than 15');
}
{
    my %taken = map { ("ex_abcdefghi$_" => 1) } 0 .. 998;
    my $n = $P->pick_parking_name('abcdefghijkl', taken => sub { $taken{$_[0]} });
    like($n, qr/^ex_abcdefgh\d{1,4}$/, 'falls back to the 4-digit form when 3 digits run out');
    ok(length($n) <= 15, 'fallback fits');
}
is($P->pick_parking_name('bob', preferred => 'ex_bob42', taken => sub { 0 }),
   'ex_bob42', 'export-time name used while free');
like($P->pick_parking_name('bob', preferred => 'ex_bob42', taken => sub { $_[0] eq 'ex_bob42' }),
     qr/^ex_bob\d+$/, 'new name when the preferred one was taken');
like($P->pick_parking_name('bob', preferred => 'alice', taken => sub { 0 }),
     qr/^ex_bob\d+$/, 'a preferred name outside the ex_ format is ignored');

# --- tiers -----------------------------------------------------------------

{
    my $now = Time::Local::timegm(0, 0, 0, 15, 11, 2026);
    my %base = (now => $now, login_from => 0);
    is($P->classify(%base, newest => $now - 1 * $YEAR, mailable => 1), 'active', '1 year: active');
    is($P->classify(%base, newest => $now - 3 * $YEAR, mailable => 1), 'notice', '3 years, mailable: notice');
    is($P->classify(%base, newest => $now - 3 * $YEAR, mailable => 0), 'undeliverable', '3 years, no address');
    is($P->classify(%base, newest => $now - 11 * $YEAR, mailable => 1), 'immediate', '11 years: immediate');
    is($P->classify(%base, newest => $now - 11 * $YEAR, mailable => 0), 'immediate', '11 years, no address: immediate');

    my $c4 = $P->login_history_from(4);
    is($c4, Time::Local::timegm(0, 0, 0, 11, 4, 2019), 'cluster4 history starts 2019-05-11');
    is($P->login_history_from(3), 0, 'cluster3 history complete');
    is($P->classify(%base, login_from => $c4, newest => $now - 11 * $YEAR, mailable => 1),
       'notice', 'cluster4, 11 years by other signals: notice, not immediate');
    is($P->classify(%base, login_from => $c4, newest => $now - 11 * $YEAR, mailable => 0),
       'undeliverable', 'cluster4 with no address: undeliverable');
}

# --- park / unpark with fakes ----------------------------------------------

package FakeDBH;
sub new { bless { sql => [], users => {}, nextid => 900, err => 0 }, shift }
sub err { $_[0]{err} }
sub errstr { 'fake error' }
sub begin_work { 1 }
sub commit { 1 }
sub rollback { 1 }
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, [ $sql, @a ];
    if ($sql =~ /^INSERT INTO renames/) {
        $s->{mysql_insertid} = scalar @{ $s->{sql} };
        $s->{renames}{ $s->{mysql_insertid} } = { token => $a[0], userid => $a[1], fromuser => $a[2], touser => $a[3], payid => 0 };
    }
    if ($sql =~ /^UPDATE renames SET payid=\? WHERE renid=\?/) {
        $s->{renames}{ $a[1] }{payid} = $a[0] if $s->{renames}{ $a[1] };
    }
    if ($sql =~ /^DELETE FROM renames WHERE renid=\?/) {
        delete $s->{renames}{ $a[0] };
    }
    if ($sql =~ /^INSERT INTO user \(/) {
        $s->{mysql_insertid} = ++$s->{nextid};
        $s->{users}{ $a[0] } = { userid => $s->{nextid}, statusvis => 'X', clusterid => 0, name => $a[3] };
    }
    if ($sql =~ /^DELETE FROM user WHERE userid=\? AND user=\?/) {
        my $h = $s->{users}{ $a[1] };
        return 0 unless $h && $h->{userid} == $a[0] && $h->{name} eq $a[2];
        delete $s->{users}{ $a[1] };
        return 1;
    }
    return 1;
}
sub selectrow_hashref {
    my ($s, $sql, undef, @a) = @_;
    return $s->{users}{ $a[0] } if $sql =~ /FROM user WHERE user=\?/;
    return undef;
}
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    if ($sql =~ /token NOT LIKE '\[%' AND renid >/) {
        my ($uid) = @a;
        my ($park) = sort { $b <=> $a } grep { $s->{renames}{$_}{userid} == $uid
            && $s->{renames}{$_}{token} eq '[parked]' } keys %{ $s->{renames} || {} };
        return scalar grep { $_ > ($park || 0) && $s->{renames}{$_}{userid} == $uid
            && $s->{renames}{$_}{token} !~ /^\[/ } keys %{ $s->{renames} || {} };
    }
    if ($sql =~ /FROM renames WHERE userid=\? AND token IN/) {
        my ($id) = sort { $b <=> $a } grep { my $r = $s->{renames}{$_};
                       $r->{userid} == $a[0] && ($r->{token} eq $a[1] || $r->{token} eq $a[2]) }
                   keys %{ $s->{renames} || {} };
        return () unless $id;
        my $r = $s->{renames}{$id};
        return ($r->{fromuser}, $r->{touser}, $r->{token}, $r->{payid});
    }
    return $s->{locked} ? 0 : 1 if $sql =~ /GET_LOCK/;
    return 1 if $sql =~ /RELEASE_LOCK/;
    return 0;
}
sub selectcol_arrayref {
    my ($s, $sql, undef, @a) = @_;
    if ($sql =~ /FROM renames WHERE token=\? AND touser=\?/) {
        return [ map { $_->[3] } grep { $_->[0] =~ /^INSERT INTO renames/ && $_->[1] eq $a[0] && $_->[4] eq $a[1] } @{ $s->{sql} } ];
    }
    return [];
}

package FakeU;
our @LOG;
sub new { my ($c, %o) = @_; bless { journaltype => 'P', statusvis => 'V', clusterid => 3, caps => 1, %o }, $c }
sub rename_links_in { my $s = shift; push @LOG, "links_in:$s->{user}"; return @{ $s->{fwd} || [] } }
sub rename_username {
    my ($s, $to, %o) = @_;
    if ($s->{refuse}) { ${ $o{errref} } = 'changed since it was loaded' if $o{errref}; return 0 }
    push @LOG, "rename:$s->{user}->$to";
    $s->{last_where} = $o{user_where};
    $s->{user} = $to;
    return 1;
}

package main;

our ($DBH, %USERS, %PROPS, @HIST);
our $REAL_RECHECK = \&LJ::Purge::recheck;
{
    no warnings qw(once redefine);
    *LJ::get_db_writer = sub { $DBH };
    *LJ::get_db_reader = sub { $DBH };
    *LJ::load_user = sub { $USERS{ $_[0] } };
    *LJ::load_userid = sub { (grep { $_->{userid} == $_[0] } values %USERS)[0] };
    *LJ::set_userprop = sub { my ($u, $k, $v) = @_; $PROPS{ $u->{user} }{$k} = $v; 1 };
    *LJ::load_user_props = sub { my $u = shift; $u->{renamedto} = $PROPS{ $u->{user} }{renamedto}; 1 };
    *LJ::statushistory_add = sub { push @HIST, [@_] };
    *LJ::MemCache::delete = sub { 1 };
    *LJ::Purge::recheck = sub { ('immediate', { newest => 0 }) };
    *LJ::Purge::_username_taken = sub { $DBH->{users}{ $_[1] } ? 1 : 0 };
    $LJ::USER_DOMAIN = 'insanejournal.com';
    $LJ::MAX_DVERSION = 10;
}

{
    $DBH = FakeDBH->new;
    @FakeU::LOG = ();
    @FIRED = ();
    my $fwd = FakeU->new(userid => 2, user => 'oldfwd', statusvis => 'R');
    $PROPS{oldfwd}{renamedto} = 'sleepy';
    my $u = FakeU->new(userid => 1, user => 'sleepy', fwd => ['oldfwd']);
    %USERS = (oldfwd => $fwd, sleepy => $u);

    my $park = LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_sleepy7', batch => 3);
    is($park, 'ex_sleepy7', 'parked under the export-time name');
    is_deeply([ @FakeU::LOG[0, 1] ], [ 'links_in:sleepy', 'rename:sleepy->ex_sleepy7' ],
              'forwards collected before the rename');
    is($PROPS{oldfwd}{renamedto}, 'ex_sleepy7', 'inbound forward repointed at the parking name');

    my $ph = $DBH->{users}{sleepy};
    ok($ph && $ph->{statusvis} eq 'X' && $ph->{clusterid} == 0 && $ph->{name} eq $LJ::Purge::PLACEHOLDER_NAME,
       'purged placeholder holds the old name');
    ok((grep { $_->[0] =~ /DELETE FROM email_aliases/ && $_->[1] eq 'sleepy@insanejournal.com' } @{ $DBH->{sql} }),
       'old name email alias removed');
    ok((grep { $_->[0] =~ /^INSERT INTO renames/ && $_->[1] eq '[parked]' && $_->[3] eq 'sleepy' && $_->[4] eq 'ex_sleepy7' } @{ $DBH->{sql} }),
       'park recorded in renames');
    ok((grep { $_->[0] =~ /^REPLACE INTO expunged_users/ && $_->[1] == $ph->{userid} && $_->[2] eq 'sleepy' } @{ $DBH->{sql} }),
       'freed name put on the purged usernames list under the placeholder');
    is(LJ::Purge->parked_from($u), 'sleepy', 'parked_from finds the old name');
    is_deeply(\@FIRED, [ [ 1, $ph->{userid} ] ],
              'name-freed notice fired for the parked account, naming the placeholder');

    # unpark while unclaimed
    $USERS{ex_sleepy7} = $u;
    my $old = LJ::Purge->unpark($u);
    is($old, 'sleepy', 'unpark restores the old name');
    is($u->{user}, 'sleepy', 'account renamed back');
    ok(!$DBH->{users}{sleepy}, 'placeholder removed');
    is($PROPS{oldfwd}{renamedto}, 'sleepy', 'forward points back at the restored name');
    is(LJ::Purge->parked_from($u), undef, 'no longer parked after unpark');
}

{
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 5, user => 'gone');
    %USERS = (gone => $u);
    my $park = LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_gone1');
    is($park, 'ex_gone1', 'parked');

    # a token holder claims the name: the rename page moves the placeholder
    # aside, and the buyer's live account now holds it
    $DBH->{users}{gone} = { userid => 77, statusvis => 'V', clusterid => 3, name => 'buyer' };
    my $err;
    is(LJ::Purge->unpark($u, errref => \$err), undef, 'unpark refuses once claimed');
    like($err, qr/claimed/, 'and says why');
    is($u->{user}, 'ex_gone1', 'parked account untouched');
}

{
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 6, user => 'dry');
    %USERS = (dry => $u);
    @FakeU::LOG = ();
    @FIRED = ();
    my $park = LJ::Purge->park($u, allow => ['immediate'], dry_run => 1);
    like($park, qr/^ex_dry\d+$/, 'dry run picks a name');
    is_deeply(\@FakeU::LOG, [], 'dry run renames nothing');
    is_deeply(\@FIRED, [], 'dry run notifies nobody');
    is(scalar(@{ $DBH->{sql} }), 0, 'dry run writes nothing');
}

# --- park / unpark failure paths -------------------------------------------

{
    # the placeholder can't be created: the rename is put back and the
    # audit row is dropped, so the account is exactly as it was
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 8, user => 'wobbly');
    %USERS = (wobbly => $u);
    no warnings 'redefine';
    local *LJ::Purge::_create_placeholder = sub { ${ $_[3] } = 'boom'; 0 };
    my $err;
    is(LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_wobbly1', errref => \$err),
       undef, 'park fails when the placeholder fails');
    like($err, qr/placeholder failed: boom; rename reverted/, 'and says the rename was reverted');
    is($u->{user}, 'wobbly', 'account has its old name back');
    is(scalar(keys %{ $DBH->{renames} || {} }), 0, 'no parked row left behind');
}

{
    # a rename refused by the database (stale account, caps granted since
    # the re-check) leaves no trace
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 9, user => 'stale', refuse => 1);
    %USERS = (stale => $u);
    my $err;
    is(LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_stale1', errref => \$err),
       undef, 'park fails when the guarded rename changes no row');
    is(scalar(keys %{ $DBH->{renames} || {} }), 0, 'audit row removed');
    ok(!$DBH->{users}{stale}, 'no placeholder made');
}

{
    # another process holds the lock for this account
    $DBH = FakeDBH->new;
    $DBH->{locked} = 1;
    my $u = FakeU->new(userid => 10, user => 'busy');
    %USERS = (busy => $u);
    my $err;
    is(LJ::Purge->park($u, allow => ['immediate'], errref => \$err), undef, 'park refuses while locked');
    like($err, qr/another process/, 'and says why');
}

{
    # A parked, B claims the name with a token, later B is parked too and a
    # new placeholder holds the name. A's undo must not take B's placeholder.
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 11, user => 'twice');
    %USERS = (twice => $u);
    LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_twice1');
    $USERS{ex_twice1} = $u;
    $DBH->{users}{twice} = { userid => 999, statusvis => 'X', clusterid => 0,
                             name => $LJ::Purge::PLACEHOLDER_NAME };
    my $err;
    is(LJ::Purge->unpark($u, errref => \$err), undef, "undo refuses another parking's placeholder");
    like($err, qr/claimed/, 'and says the name was claimed');
    is($DBH->{users}{twice}{userid}, 999, "the other placeholder is untouched");
}

{
    # an owner who renamed with a token after parking is no longer parked
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 12, user => 'mover');
    %USERS = (mover => $u);
    LJ::Purge->park($u, allow => ['immediate'], preferred => 'ex_mover1');
    is(LJ::Purge->parked_from($u), 'mover', 'parked');
    $u->{user} = 'newname';
    is(LJ::Purge->parked_from($u), undef, 'not parked once renamed away from the parking name');
    my $err;
    is(LJ::Purge->unpark($u, errref => \$err), undef, 'so undo refuses');

    # renamed away with a token and back to the parking name: still refused
    $USERS{ex_mover1} = $u;
    $u->{user} = 'ex_mover1';
    $DBH->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) VALUES (?,0,?,?,?,NOW())",
             undef, 'tok123', 12, 'ex_mover1', 'newname');
    $DBH->do("INSERT INTO renames (token, payid, userid, fromuser, touser, rendate) VALUES (?,0,?,?,?,NOW())",
             undef, 'tok456', 12, 'newname', 'ex_mover1');
    is(LJ::Purge->unpark($u, errref => \$err), undef, 'undo refuses after a token rename, even back to the parking name');
    like($err, qr/renamed with a token/, 'and says why');
    is($u->{user}, 'ex_mover1', 'account untouched');
}

# --- exclusions and signals, against a query-routing fake --------------------

package SigDBH;
# Answers selectrow_array by the first pattern that matches the SQL. A
# pattern mapped to 'DIE' fails the query the way a dropped connection does.
sub new { my ($c, @routes) = @_; bless { routes => \@routes }, $c }
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{seen} }, $sql;
    my @r = @{ $s->{routes} };
    while (my ($re, $v) = splice(@r, 0, 2)) {
        next unless $sql =~ $re;
        if (!ref $v && $v eq 'DIE') {
            die "fake: lost connection\n" if $s->{RaiseError};
            return;
        }
        my @v = ref $v eq 'CODE' ? $v->(@a) : ref $v eq 'ARRAY' ? @$v : ($v);
        return wantarray ? @v : $v[0];
    }
    return wantarray ? () : undef;
}
sub selectrow_hashref { undef }
# Whole-table reads answer from {all}, a sub given the SQL.
sub selectall_arrayref {
    my ($s, $sql) = @_;
    push @{ $s->{seen} }, $sql;
    return $s->{all} ? $s->{all}->($sql) : [];
}

package main;

{
    no warnings qw(redefine once);
    my $now = 1_797_000_000;   # December 2026
    my $YEAR = $LJ::Purge::SECONDS_PER_YEAR;
    my $old = sub { my ($y, $m, $d) = (gmtime($now - $_[0] * $YEAR))[5,4,3];
                    sprintf("%04d-%02d-%02d 00:00:00", $y + 1900, $m + 1, $d) };

    my ($prim, $clus, $mast);
    local *LJ::get_db_writer = sub { $prim };
    local *LJ::get_db_reader = sub { $prim };
    local *LJ::get_cluster_master = sub { $clus->{ $_[0]{clusterid} } };
    local *LJ::get_cluster_reader = sub { $clus->{ $_[0]{clusterid} } };
    local *LJ::get_dbh = sub { $mast };
    local $LJ::MASTER_ACCOUNTS = 1;

    my $idle_cluster = sub { SigDBH->new(qr/clustertrack2/ => 0, qr/talk2/ => undef, qr/sessions/ => 0) };
    $prim = SigDBH->new(qr/userusage/ => [ $old->(12), $old->(12) ], qr/priv_map/ => 0,
                        qr/renames/ => 0);
    $clus = { 1 => $idle_cluster->(), 4 => $idle_cluster->() };

    # keyring: a sign-in to the keyring counts even with no switch into the journal
    $mast = SigDBH->new(qr/FROM master_link/ => [ 55, 0 ],
                        qr/FROM master_session/ => [ $now - 30 * 86400, $now - 86400 ]);
    my $u = { userid => 1, user => 'keyed', clusterid => 1, journaltype => 'P' };
    my $s = LJ::Purge->signals($u, now => $now);
    is($s->{keyring}, $now - 30 * 86400, 'keyring sign-in counts as activity');
    is(LJ::Purge->classify(%$s, now => $now), 'active', 'so the journal is active');

    $mast = SigDBH->new(qr/FROM master_link/ => [ 55, 0 ],
                        qr/FROM master_session/ => [ $now - 5 * $YEAR, $now + 86400 ]);
    is(LJ::Purge->signals($u, now => $now)->{keyring}, $now, 'a live keyring session counts as now');

    $mast = SigDBH->new(qr/FROM master_link/ => [ undef, undef ]);
    $s = LJ::Purge->signals($u, now => $now);
    is($s->{keyring}, 0, 'no keyring link, no keyring activity');
    is(LJ::Purge->classify(%$s, now => $now), 'immediate', 'idle 12 years on a full-history shard');

    # a failed query stops the run instead of reading as "idle"
    $clus->{1} = SigDBH->new(qr/clustertrack2/ => 'DIE');
    ok(!eval { LJ::Purge->signals($u, now => $now); 1 }, 'a failed activity read dies');
    $clus->{1} = $idle_cluster->();

    # an asylum on a full-history shard whose maintainer is on cluster4
    my $maint = { userid => 2, user => 'mod', clusterid => 4, journaltype => 'P', statusvis => 'V' };
    local *LJ::load_rel_user = sub { [2] };
    local *LJ::load_userids = sub { { 2 => $maint } };
    local *LJ::load_userid = sub { $maint };
    my $comm = { userid => 3, user => 'oldcomm', clusterid => 1, journaltype => 'C' };
    $s = LJ::Purge->signals($comm, now => $now);
    is($s->{login_from}, LJ::Purge->login_history_from(4),
       "a maintainer's incomplete login history carries to the asylum");
    is(LJ::Purge->classify(%$s, mailable => 1, now => $now), 'notice',
       'so the asylum gets a notice rather than parking at once');

    local *LJ::load_rel_user = sub { undef };
    ok(!eval { LJ::Purge->signals($comm, now => $now); 1 }, 'a failed maintainer lookup dies');

    # hard exclusions
    my $free = sub { { userid => 4, journaltype => 'P', statusvis => 'V', clusterid => 1, caps => 1, @_ } };
    is(LJ::Purge->exclusion_reason($free->(user => 'system')), 'site account', 'system is never parked');
    {
        local @LJ::PROTECTED_USERNAMES = ('^ex_');
        is(LJ::Purge->exclusion_reason($free->(user => 'ex_parked12')), 'site account',
           'an ex_ name (already parked or moved aside) is never parked');
    }
    {
        local @LJ::PURGE_NEVER_PARK = ('helpdesk');
        is(LJ::Purge->exclusion_reason($free->(user => 'helpdesk')), 'site account',
           'configured site journals are never parked');
    }
    {
        local %LJ::FIXED_ALIAS = (payments => 'owner@example.com');
        is(LJ::Purge->exclusion_reason($free->(user => 'payments')), 'site mail alias',
           'a name with a fixed site alias is never parked');
    }
    $prim = SigDBH->new(qr/email_aliases/ => 1);
    is(LJ::Purge->exclusion_reason($free->(user => 'billing')), 'site mail alias',
       'a name whose alias forwards somewhere other than its owner is never parked');
    $prim = SigDBH->new(qr/email_aliases/ => 'DIE');
    ok(!eval { LJ::Purge->exclusion_reason($free->(user => 'billing')); 1 },
       'a failed alias check dies rather than allowing the park');
    $prim = SigDBH->new(qr/priv_map/ => 1);
    is(LJ::Purge->exclusion_reason($free->(user => 'oldadmin')), 'holds admin privileges',
       'privilege holders are never parked');
    $prim = SigDBH->new(qr/priv_map/ => 0, qr/renames/ => 0);
    is(LJ::Purge->exclusion_reason($free->(user => 'plain')), undef, 'an ordinary free journal is eligible');
    ok(!(grep { /payments|payitems|coupon|support/ } @{ $prim->{seen} || [] }),
       'only current caps protect: payments, gifts, coupons and support requests are not consulted');
    is(LJ::Purge->exclusion_reason($free->(user => 'paid', caps => 1 << 3)), 'protected caps',
       'a paid journal is not');
    $prim = SigDBH->new(qr/priv_map/ => 'DIE');
    ok(!eval { LJ::Purge->exclusion_reason($free->(user => 'plain')); 1 },
       'a failed exclusion check dies rather than allowing the park');

    # an owner parking their own journal
    $prim = SigDBH->new(qr/priv_map/ => 0, qr/rendate/ => 0, qr/renames/ => 0);
    is(LJ::Purge->exclusion_reason($free->(user => 'paid', caps => 1 << 3), voluntary => 1), undef,
       'an owner may park a paid journal');
    is_deeply([ $REAL_RECHECK->('LJ::Purge', $free->(user => 'paid', caps => 1 << 3), voluntary => 1) ],
              [ 'self', {} ], 'a voluntary park skips the idleness test');
    ok(!(grep { /loginlog|clustertrack|log2/ } @{ $prim->{seen} }), 'no activity is read for it');
    $prim = SigDBH->new(qr/priv_map/ => 1);
    is(($REAL_RECHECK->('LJ::Purge', $free->(user => 'oldadmin'), voluntary => 1))[1],
       'holds admin privileges', 'privilege holders still cannot park themselves');
    is(($REAL_RECHECK->('LJ::Purge', $free->(user => 'system'), voluntary => 1))[1],
       'site account', 'nor can site accounts');
    $prim = SigDBH->new(qr/priv_map/ => 0, qr/rendate/ => 1, qr/renames/ => 0);
    like(($REAL_RECHECK->('LJ::Purge', $free->(user => 'flipper'), voluntary => 1))[1],
         qr/in the last 7 days/, 'a journal parked or restored recently must wait');
}

{
    # an owner's own park: the rename isn't guarded on free caps
    $DBH = FakeDBH->new;
    my $u = FakeU->new(userid => 30, user => 'chooser', caps => 1 << 3);
    %USERS = (chooser => $u);
    my $park = LJ::Purge->park($u, voluntary => 1, preferred => 'ex_chooser1', remote => $u);
    is($park, 'ex_chooser1', 'owner parks their own paid journal');
    is($u->{last_where}, "statusvis='V'", 'only visibility guards a voluntary rename');
    $DBH = FakeDBH->new;
    my $b = FakeU->new(userid => 31, user => 'batchy');
    %USERS = (batchy => $b);
    LJ::Purge->park($b, allow => ['immediate'], preferred => 'ex_batchy1');
    like($b->{last_where}, qr/caps & \?/, 'a batch rename is still guarded on free caps');
}

# --- the shared rename ------------------------------------------------------

{
    # LJ::User needs the whole site to load, so take rename_username from the
    # source and run it against a fake handle.
    open(my $fh, '<', "$repo/cgi-bin/LJ/User.pm") or die "User.pm: $!";
    my $src = do { local $/; <$fh> };
    my ($tables) = $src =~ /^(our \@USERNAME_TABLES = .*?;)$/m;
    my ($sub)    = $src =~ /^(sub rename_username \{.*?^\})$/ms;
    ok($tables && $sub, 'found rename_username in User.pm');
    eval "package LJ::User; $tables $sub 1" or die $@;
    like($tables, qr/\bthemecustom\b/, 'S1 theme colours move with the name');

    package RenDBH;
    sub new { my ($c, %o) = @_; bless { log => [], %o }, $c }
    sub err { $_[0]{err} }
    sub errstr { $_[0]{errstr} || 'fake error' }
    sub selectrow_array { 0 }
    sub do {
        my ($s, $sql, undef, @a) = @_;
        $s->{err} = 0;
        push @{ $s->{log} }, [ $sql, @a ];
        my ($t) = $sql =~ /^UPDATE (\w+)/;
        if ($s->{missing} && $t eq $s->{missing}) { $s->{err} = 1146; return undef; }
        if ($s->{broken}  && $t eq $s->{broken}  && $a[0] ne $s->{from}) { $s->{err} = 1205; return undef; }
        return $t eq 'user' && $sql =~ /SET user=\? WHERE userid=/ ? $s->{user_rows} : 1;
    }
    package main;

    no warnings qw(redefine once);
    local *LJ::canonical_username = sub { lc $_[0] };
    local *LJ::memcache_kill = sub { 1 };
    local *LJ::infohistory_add = sub { 1 };
    local *LJ::procnotify_add = sub { 1 };
    my $ren;
    local *LJ::get_db_writer = sub { $ren };
    my $u = bless { userid => 7, user => 'alice' }, 'LJ::User';

    $ren = RenDBH->new(user_rows => 1);
    is($u->rename_username('bob'), 1, 'rename succeeds');
    like($ren->{log}[0][0], qr/^UPDATE user SET user=\? WHERE userid=\? AND user=\?/,
         'user row matched by userid and old name');
    is($u->{user}, 'alice', 'caller object is not modified');

    my $err;
    $ren = RenDBH->new(user_rows => 0);
    is($u->rename_username('bob', errref => \$err), 0, 'a stale account is not renamed');
    like($err, qr/changed since it was loaded/, 'and says why');
    is(scalar @{ $ren->{log} }, 1, 'and no other table is touched');

    $ren = RenDBH->new(user_rows => 1, missing => 'themecustom');
    is($u->rename_username('bob'), 1, 'a missing optional table is skipped');

    $ren = RenDBH->new(user_rows => 1, broken => 'style', from => 'alice');
    is($u->rename_username('bob', errref => \$err), 0, 'a failing table fails the rename');
    my @undo = grep { $_->[1] eq 'alice' } @{ $ren->{log} };
    is_deeply([ map { ($_->[0] =~ /^UPDATE (\w+)/)[0] } @undo ], [qw(overrides useridmap user)],
              'tables already renamed are put back, newest first');
}

# --- notices ----------------------------------------------------------------

{
    my @items = (
        { userid => 1, user => 'alpha', parkname => 'ex_alpha1', journaltype => 'P' },
        { userid => 2, user => 'beta', parkname => 'ex_beta2', journaltype => 'P' },
        { userid => 3, user => 'gamma', parkname => 'ex_gamma3', journaltype => 'C' },
    );

    local $LJ::SITENAMESHORT = 'InsaneJournal';
    local $LJ::SITEROOT = 'https://www.insanejournal.com';
    my ($subj, $body) = LJ::Purge->notice_email(journals => [ $items[1] ], date => 'January 15, 2027');
    like($subj, qr/beta will be freed on January 15, 2027/, 'single-journal subject names it and the date');
    like($body, qr/rename beta to ex_beta2/, 'body gives the parking name');
    like($body, qr{https://www\.insanejournal\.com/login\.bml}, 'body links to login');
    unlike($body, qr/\[(?:username|date|ex_name)\]/, 'no placeholders left');

    ($subj, $body) = LJ::Purge->notice_email(journals => [ @items[0, 2] ], date => 'January 15, 2027');
    like($subj, qr/usernames will be freed/, 'several journals: plural subject');
    like($body, qr/alpha\s+->\s+ex_alpha1/, 'lists each journal');
    like($body, qr/gamma\s+->\s+ex_gamma3/, 'including the asylum');
    like($body, qr/any maintainer logging in/, 'says how an asylum is kept');
}

# --- bounces and complaints, against a query-routing fake -------------------

{
    no warnings qw(redefine once);
    my %rows;   # address => [ reason, source, bounce_type ]
    my $prim = SigDBH->new(
        qr/LIKE 'Permanent/ => sub { my ($a) = @_; my $r = $rows{$a};
                                     $r && $r->[0] eq 'bounce_permanent' && $r->[1] eq 'ses'
                                        && $r->[2] =~ m{^Permanent/} ? 1 : 0 },
        qr/reason IN \('complaint'/ => sub { my $r = $rows{ $_[0] };
                                     $r && $r->[0] =~ /^(complaint|bounce_transient|manual)$/ ? 1 : 0 },
    );
    local *LJ::get_db_writer = sub { $prim };
    local *LJ::get_db_reader = sub { $prim };
    my @maint;
    local *LJ::Purge::_maintainers = sub { @maint };
    my $mk = sub { my ($email, $sv) = @_;
                   bless { journaltype => 'P', statusvis => $sv || 'V', email => $email }, 'FakeMailU' };

    my $pat = $mk->('Pat@Example.com');
    $rows{'pat@example.com'} = [ 'bounce_permanent', 'ses', 'SES-MessageRejected' ];
    ok(!LJ::Purge->bounced_since($pat, 0), 'an SES API rejection is not a bounce');
    $rows{'pat@example.com'} = [ 'bounce_permanent', 'ses', 'Permanent/General' ];
    ok(LJ::Purge->bounced_since($pat, 0), 'a delivered hard bounce is');
    ok(!LJ::Purge->complaint_hold($pat), 'and is not a complaint hold');
    $rows{'pat@example.com'} = [ 'complaint', 'ses', '' ];
    ok(!LJ::Purge->bounced_since($pat, 0), 'a complaint is not a bounce');
    ok(LJ::Purge->complaint_hold($pat), 'a complaint holds the account in the notice flow');

    my $asylum = bless { journaltype => 'C' }, 'FakeMailU';
    @maint = ($mk->('a@example.com'), $mk->('b@example.com'), $mk->('c@example.com', 'D'));
    $rows{'a@example.com'} = [ 'bounce_permanent', 'ses', 'Permanent/General' ];
    ok(!LJ::Purge->bounced_since($asylum, 0), 'an asylum with one working maintainer has not bounced');
    $rows{'b@example.com'} = [ 'bounce_permanent', 'ses', 'Permanent/NoEmail' ];
    ok(LJ::Purge->bounced_since($asylum, 0), 'every visible maintainer bounced: the asylum has');

    # A bounce on one spelling of an inbox counts for every spelling of it.
    %rows = ();
    my @hard = ([ 'Jo.Smith+rp@gmail.com', 1_797_000_500 ], [ 'old@example.org', 1_700_000_000 ]);
    $prim->{all} = sub { $_[0] =~ /Permanent/ && $_[0] =~ /expires_at/ ? [ map { [@$_] } @hard ] : [] };
    LJ::Purge->_forget_bounced_keys;
    my $jo = $mk->('josmith+other@googlemail.com');
    ok(LJ::Purge->bounced_since($jo, 1_797_000_000), 'a bounce on another +tag/dot spelling marks the inbox bounced');
    ok(!LJ::Purge->bounced_since($jo, 1_797_000_600), 'but only a bounce after the notice counts');
    ok(LJ::Purge->bounced_since($mk->('OLD+x@example.org'), 0), 'any domain: +tag variants share the bounce');
    ok(!LJ::Purge->bounced_since($mk->('fresh@example.org'), 0), 'a different inbox is untouched');

    ok(LJ::Purge->_suppressed('jo.smith+new@gmail.com'), 'a spelling of a bounced inbox is suppressed for notices');
    ok(!LJ::Purge->_suppressed('someone.else@gmail.com'), 'other inboxes are not');

    # A complaint on another spelling stops the notice too, and holds the
    # account for its full notice period instead of parking it early.
    $prim->{all} = sub { $_[0] =~ /address LIKE/
        ? [ { address => 'kim+a@gmail.com', reason => 'complaint', source => 'ses', added_at => 1 } ] : [] };
    LJ::Purge->_forget_bounced_keys;
    ok(LJ::Purge->_suppressed('kim+b@gmail.com'), 'a complaint covers the inbox');
    ok(LJ::Purge->complaint_hold($mk->('kim+b@gmail.com')), 'and is a complaint hold');
    ok(!LJ::Purge->bounced_since($mk->('kim+b@gmail.com'), 0), 'not a bounce');
    ok(!LJ::Purge->complaint_hold($mk->('lee@gmail.com')), 'other inboxes are not held');
    delete $prim->{all};
    LJ::Purge->_forget_bounced_keys;
}

{
    local @LJ::PURGE_UNMAILABLE_DOMAINS = ('aim.com', 'Yopmail.com');
    ok(LJ::Purge->unmailable_domain('x+y@AIM.com'), 'listed domain is unmailable');
    ok(LJ::Purge->unmailable_domain('a@yopmail.com'), 'case-insensitive');
    ok(!LJ::Purge->unmailable_domain('a@aol.com'), 'unlisted domain is mailable');
    ok(!LJ::Purge->unmailable_domain('a@notaim.com'), 'whole-domain match only');
}

{
    local @LJ::PURGE_UNMAILABLE_DOMAINS = ();
    ok(LJ::Purge->unmailable_domain('a@skiff.com'), 'built-in list applies when config is empty');
    ok(!LJ::Purge->unmailable_domain('a@gmail.com'), 'and leaves live providers alone');
}

{
    package FakeMailU;
    sub email_raw { $_[0]{email} }
}

# --- dead rename redirects ---------------------------------------------------

{
    no warnings qw(redefine once);
    my %acct = (
        oldname  => { userid => 21, user => 'oldname',  statusvis => 'R', renamedto => 'gone' },
        gone     => { userid => 22, user => 'gone',     statusvis => 'X', name => 'x' },
        hop1     => { userid => 23, user => 'hop1',     statusvis => 'R', renamedto => 'hop2' },
        hop2     => { userid => 24, user => 'hop2',     statusvis => 'R', renamedto => 'gone' },
        alive    => { userid => 25, user => 'alive',    statusvis => 'R', renamedto => 'living' },
        living   => { userid => 26, user => 'living',   statusvis => 'V' },
        todel    => { userid => 27, user => 'todel',    statusvis => 'R', renamedto => 'deleted' },
        deleted  => { userid => 28, user => 'deleted',  statusvis => 'D' },
        nowhere  => { userid => 29, user => 'nowhere',  statusvis => 'R', renamedto => 'neverwas' },
        empty    => { userid => 30, user => 'empty',    statusvis => 'R', renamedto => '' },
        loopa    => { userid => 31, user => 'loopa',    statusvis => 'R', renamedto => 'loopb' },
        loopb    => { userid => 32, user => 'loopb',    statusvis => 'R', renamedto => 'loopa' },
        toparked => { userid => 33, user => 'toparked', statusvis => 'R', renamedto => 'held' },
        held     => { userid => 34, user => 'held',     statusvis => 'X', name => $LJ::Purge::PLACEHOLDER_NAME },
        toold    => { userid => 35, user => 'toold',    statusvis => 'R', renamedto => 'ex_old1' },
        ex_old1  => { userid => 36, user => 'ex_old1',  statusvis => 'V' },
        tonew    => { userid => 37, user => 'tonew',    statusvis => 'R', renamedto => 'ex_new1' },
        ex_new1  => { userid => 38, user => 'ex_new1',  statusvis => 'V' },
        viahop   => { userid => 39, user => 'viahop',   statusvis => 'R', renamedto => 'toold' },
        todelp   => { userid => 40, user => 'todelp',   statusvis => 'R', renamedto => 'ex_del1' },
        ex_del1  => { userid => 41, user => 'ex_del1',  statusvis => 'D' },
    );
    my $NOW = 1_800_000_000;
    my %parked_at = (36 => $NOW - 15 * 86400, 38 => $NOW - 13 * 86400, 41 => $NOW - 30 * 86400);
    local *LJ::Purge::_parked_at = sub { $parked_at{ $_[1] } };
    local *LJ::Purge::_redirect_target = sub { my $id = $_[1];
        my ($a) = grep { $_->{userid} == $id } values %acct; $a->{renamedto} };
    local *LJ::Purge::_user_by_name = sub { $acct{ $_[1] } };
    my $why = sub { LJ::Purge->dead_redirect_reason($acct{ $_[0] }, now => $NOW) };

    like($why->('oldname'), qr/was purged/, 'a redirect to a purged journal is dead');
    like($why->('hop1'), qr/was purged/, 'followed through a chain of redirects');
    is($why->('alive'), undef, 'a redirect to a live journal is kept');
    is($why->('todel'), undef, 'a redirect to a deleted (undeletable) journal is kept');
    like($why->('nowhere'), qr/does not exist/, 'a redirect to a missing journal is dead');
    is($why->('empty'), undef, 'a redirect with no target recorded is left for a look');
    is($why->('loopa'), undef, 'a redirect loop is left alone');
    is($why->('toparked'), undef, 'a redirect to a parking placeholder is left for a look');
    is($why->('living'), undef, 'a journal that is not a redirect is never touched');

    like($why->('toold'), qr/parked 15 days ago/, 'a redirect to a journal parked 2+ weeks goes');
    is($why->('tonew'), undef, 'a redirect to a journal parked under 2 weeks stays');
    like($why->('viahop'), qr/parked/, 'parked target reached through a chain');
    is($why->('todelp'), undef, 'a parked journal since deleted keeps its redirects');
    {
        local $LJ::PURGE_FREE_PARKED_REDIRECT_DAYS = 0;
        is($why->('toold'), undef, 'days set to 0 keeps redirects to parked journals');
    }
    {
        local $LJ::PURGE_FREE_PARKED_REDIRECT_DAYS = 10;
        like($why->('tonew'), qr/parked 13 days/, 'the wait is configurable');
    }

    local *LJ::Purge::_redirect_target = sub { die "fake: lost connection\n" };
    ok(!eval { LJ::Purge->dead_redirect_reason($acct{oldname}); 1 },
       'a failed read dies instead of reading as dead');
}
