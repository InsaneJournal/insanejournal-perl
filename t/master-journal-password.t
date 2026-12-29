# -*-perl-*-
#
# A keyring changes the password of a journal it holds.
#
# Linking is a transfer of control, so this is ordinary account management --
# under two guardrails. It is refused while the link can still be contested,
# so a freshly linked (perhaps stolen) journal cannot have its undo disarmed
# before the owner has read their mail. And it carries its own undo, mailed to
# every recoverable address, which puts the old credential back AND ends the
# link that authorised the change. The previous credential is kept for that
# window only, exactly as password2 stored it, and destroyed on use, on
# supersession, on unlink and on expiry.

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
require LJ::MasterAccount::JournalPassword;

my $MID = 5;
my $OTHER_MID = 6;
my $UID = 90;
my $NOW = time();
my $WINDOW = 7 * 86400;

package FakeU;
sub new { my ($c, $id, %o) = @_; bless { userid => $id, dversion => 10, %o }, $c }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
sub dversion { $_[0]{dversion} }
sub set_password { my ($s, $pw) = @_; push @{ $s->{set} }, $pw; 1 }
sub kill_all_sessions { $_[0]{killed}++; 1 }

# The masteracct database: the link row, today's change count, the undo row.
package FakeMaster;
sub new {
    my ($c, %o) = @_;
    bless { link => $o{link}, today => $o{today} || 0, today_uid => $o{today_uid},
            undo => $o{undo}, sql => [], did => [] }, $c;
}
sub err { 0 }
sub selectrow_hashref {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /FROM master_link WHERE masterid=\? AND userid=\?/) {
        my $l = $s->{link} or return undef;
        return undef unless $a[0] == $l->{masterid} && $a[1] == $l->{userid};
        return { status => $l->{status}, timelockout => $l->{timelockout} };
    }
    if ($sql =~ /FROM master_pw_undo WHERE aaid=\?(?: AND timeexpire > \?)?/) {
        my $r = $s->{undo} or return undef;
        return undef unless $a[0] == $r->{aaid};
        return undef if $sql =~ /timeexpire > \?/ && !($r->{timeexpire} > $a[1]);
        return { %$r };
    }
    return undef;
}
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /COUNT\(\*\) FROM master_log WHERE userid=\?/) {
        # counted per journal, not per keyring
        return $a[0] == $s->{today_uid} ? $s->{today} : 0;
    }
    return undef;
}
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    push @{ $s->{did} }, [ $sql, @a ];
    if ($sql =~ /^DELETE FROM master_pw_undo WHERE aaid=\? AND timeexpire > \?/) {
        my $r = $s->{undo} or return 0;
        return 0 unless $a[0] == $r->{aaid} && $r->{timeexpire} > $a[1];
        delete $s->{undo};
        return 1;
    }
    if ($sql =~ /^DELETE FROM master_pw_undo WHERE userid=\?/) {
        my $r = $s->{undo};
        if ($r && $r->{userid} == $a[0]) { delete $s->{undo}; return 1 }
        return 0;
    }
    if ($sql =~ /^INSERT INTO master_pw_undo/) {
        my @c = qw(aaid masterid userid pwversion pwprev timecreate timeexpire);
        $s->{undo} = { map { $c[$_] => $a[$_] } 0 .. $#c };
        return 1;
    }
    return 1;
}

# The global database: the journal's password2 row.
package FakeGlobal;
sub new { my ($c, %o) = @_; bless { pw => $o{pw}, sql => [] }, $c }
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    return () unless $sql =~ /FROM password2/ && $s->{pw};
    return ($s->{pw}[0], $s->{pw}[1]);
}
package main;

our ($MASTER, $GLOBAL, %AA, @USED, @LOGGED, @NOTICES, @UNLINKED, @RESTORED, @HISTORY, $NEXT_AAID);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::_db     = sub { $MASTER };
    *LJ::get_db_writer          = sub { $GLOBAL };
    *LJ::register_authaction    = sub {
        my ($uid, $action, $arg) = @_;
        my $id = $NEXT_AAID++;
        $AA{$id} = { aaid => $id, userid => $uid, action => $action, arg1 => $arg,
                     authcode => "code$id", used => 'N' };
        return $AA{$id};
    };
    *LJ::is_valid_authaction = sub { my ($id, $c) = @_; my $a = $AA{$id} or return undef;
                                     return $a->{authcode} eq $c ? $a : undef };
    *LJ::mark_authaction_used = sub { push @USED, $_[0]; $AA{$_[0]}{used} = 'Y'; 1 };
    *LJ::infohistory_add      = sub { push @HISTORY, [ $_[0]->userid, $_[1] ]; 1 };
    *LJ::load_userid          = sub { FakeU->new($_[0]) };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %e) = @_; push @LOGGED, \%e; 1 };
    *LJ::MasterAccount::Link::send_notice = sub {
        my (undef, $mid, $u, $event, $vars, %opts) = @_;
        push @NOTICES, { mid => $mid, uid => $u->userid, event => $event, vars => $vars, opts => \%opts }; 1 };
    *LJ::MasterAccount::Link::unlink_journal = sub { my (undef, %a) = @_; push @UNLINKED, \%a; (1) };
    # The real module needs the site's crypto stack; only its one call matters here.
    $INC{'LJ/Auth/Password.pm'} = 1;
    *LJ::Auth::Password::restore_token = sub { my (undef, $u, $v, $t) = @_; push @RESTORED, [ $u->userid, $v, $t ]; 1 };
}
$LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";
$LJ::MASTER_PW_UNDO_WINDOW = $WINDOW;
$LJ::MASTER_JOURNALPW_MAX_PER_DAY = 5;

my $JP = 'LJ::MasterAccount::JournalPassword';
sub reset_world {
    my %o = @_;
    $MASTER = FakeMaster->new(
        link  => exists $o{link} ? $o{link}
               : { masterid => $MID, userid => $UID, status => 'A', timelockout => $NOW - 3600 },
        today => $o{today}, today_uid => $o{today_uid} // $UID, undo => $o{undo});
    $GLOBAL = FakeGlobal->new(pw => exists $o{pw} ? $o{pw} : [ 1, 'STORED-BYTES' ]);
    %AA = (); @USED = @LOGGED = @NOTICES = @UNLINKED = @RESTORED = @HISTORY = ();
    $NEXT_AAID = 100;
}
my $settled = sub { { masterid => $MID, userid => $UID, status => 'A', timelockout => $NOW - 3600 } };

note("guardrail 1: refused while the link can still be contested");
{
    my $u = FakeU->new($UID);
    reset_world(link => { masterid => $MID, userid => $UID, status => 'P', timelockout => 0 });
    my ($ok, $why) = $JP->may_change($MID, $u);
    ok(!$ok, "a pending link"); is($why, 'cooling', "is cooling");

    my $until = $NOW + 5 * 86400;
    reset_world(link => { masterid => $MID, userid => $UID, status => 'A', timelockout => $until });
    my %e; ($ok, $why, %e) = $JP->may_change($MID, $u);
    ok(!$ok, "an active link inside its window"); is($why, 'cooling', "is cooling");
    is($e{until}, $until, "and the page is told the date");

    reset_world();
    ($ok) = $JP->may_change($MID, $u);
    ok($ok, "past the window it is allowed");
}

note("only a journal on THIS keyring, and only one whose credential can be kept");
{
    my $u = FakeU->new($UID);
    reset_world(link => { masterid => $OTHER_MID, userid => $UID, status => 'A', timelockout => 0 });
    my ($ok, $why) = $JP->may_change($MID, $u);
    ok(!$ok, "linked to a different keyring"); is($why, 'notlinked', "reads as not linked");

    reset_world(link => undef);
    ($ok, $why) = $JP->may_change($MID, $u);
    ok(!$ok, "not linked at all"); is($why, 'notlinked', "is not linked");

    reset_world();
    ($ok, $why) = $JP->may_change($MID, FakeU->new($UID, dversion => 9));
    ok(!$ok, "a journal still on the old password store"); is($why, 'unsupported', "cannot be reverted, so is refused");

    reset_world(today => 5);
    ($ok, $why) = $JP->may_change($MID, $u);
    ok(!$ok, "five changes to this journal today"); is($why, 'ratelimit', "is the daily limit");
    reset_world(today => 4);
    ($ok) = $JP->may_change($MID, $u);
    ok($ok, "four is not");
    reset_world(today => 5, today_uid => $UID + 1);
    ($ok) = $JP->may_change($MID, $u);
    ok($ok, "and five changes to a different journal do not count: the cap is per journal, not per keyring");
}

note("the change: old credential kept verbatim, new one set, sessions killed, everyone told");
{
    my $u = FakeU->new($UID);
    reset_world();
    my ($ok, $why) = $JP->change($MID, $u, 'newpass', sessid => 77);
    ok($ok, "changed") or diag($why);

    is_deeply($u->{set}, ['newpass'], "the new password went through the journal's own setter");
    is($u->{killed}, 1, "and every journal session was killed");
    is_deeply(\@HISTORY, [[ $UID, 'password' ]], "infohistory records a password change, as self-service does");

    my $row = $MASTER->{undo};
    ok($row, "an undo row exists");
    is($row->{pwprev}, 'STORED-BYTES', "holding the password2 bytes verbatim");
    is($row->{pwversion}, 1, "and the version they were stored under");
    is($row->{masterid}, $MID, "under this keyring");
    is($row->{userid}, $UID, "for this journal");
    cmp_ok($row->{timeexpire} - $row->{timecreate}, '==', $WINDOW, "expiring after the undo window");

    my $aa = $AA{ $row->{aaid} };
    ok($aa, "the row is joined to an authaction");
    is($aa->{action}, $LJ::MasterAccount::JournalPassword::UNDO_ACTION, "of the undo kind");
    is($aa->{userid}, $UID, "keyed on the journal");
    is($aa->{arg1}, $MID, "naming the keyring");

    is(scalar @LOGGED, 1, "one log line");
    is($LOGGED[0]{action}, 'journal_password_change', "for the change");
    is($LOGGED[0]{actorid}, $MID, "attributed to the keyring");
    is($LOGGED[0]{actortype}, 'S', "as a master actor");
    is($LOGGED[0]{sessid}, 77, "from this session");

    is(scalar @NOTICES, 1, "one notice");
    is($NOTICES[0]{event}, 'journal_password_change', "of the change");
    ok(!$NOTICES[0]{opts}{current_only}, "to every recoverable address, not just the current one");
    like($NOTICES[0]{vars}{undo_url}, qr{^\Q$LJ::MASTER_SITEROOT\E/keyring/linkconfirm\.bml\?mode=pwundo&a=$row->{aaid}&c=\Q$aa->{authcode}\E$},
         "carrying the undo link");
    is($NOTICES[0]{vars}{days}, 7, "and how long it lasts");
    unlike($NOTICES[0]{vars}{undo_url}, qr/STORED-BYTES/, "the credential is not in the link");
}

note("a second change supersedes the first undo rather than sitting beside it");
{
    my $u = FakeU->new($UID);
    reset_world(undo => { aaid => 50, masterid => $MID, userid => $UID, pwversion => 1,
                          pwprev => 'OLDER', timecreate => $NOW - 100, timeexpire => $NOW + 100 });
    my ($ok) = $JP->change($MID, $u, 'newpass');
    ok($ok, "changed");
    is($MASTER->{undo}{pwprev}, 'STORED-BYTES', "the outstanding undo now reverts to the credential just replaced");
    isnt($MASTER->{undo}{aaid}, 50, "under a new token");
    my ($del) = grep { $_->[0] =~ /^DELETE FROM master_pw_undo WHERE userid=\?/ } @{ $MASTER->{did} };
    ok($del, "the older row was deleted first");
}

note("refused changes write nothing");
{
    my $u = FakeU->new($UID);
    reset_world(link => { masterid => $MID, userid => $UID, status => 'A', timelockout => $NOW + 86400 });
    my ($ok, $why) = $JP->change($MID, $u, 'newpass');
    ok(!$ok, "refused inside the window"); is($why, 'cooling', "as cooling");
    ok(!$u->{set}, "no password set"); ok(!$u->{killed}, "no session killed");
    ok(!$MASTER->{undo}, "no undo row"); is(scalar @NOTICES, 0, "no notice");

    reset_world(pw => undef);
    ($ok, $why) = $JP->change($MID, $u, 'newpass');
    ok(!$ok, "no stored credential to keep"); is($why, 'unsupported', "is refused");
    ok(!$u->{set}, "and nothing was set");

    reset_world();
    ($ok, $why) = $JP->change($MID, $u, '');
    ok(!$ok, "a blank password"); is($why, 'badpassword', "is refused");
    ($ok, $why) = $JP->change($MID, $u, 'x' x 31);
    ok(!$ok, "an over-long one"); is($why, 'badpassword', "too");
}

note("the undo: reverts the credential and ends the link, once");
{
    my $u = FakeU->new($UID);
    reset_world();
    $JP->change($MID, $u, 'newpass');
    my $aaid = $MASTER->{undo}{aaid};
    my $code = $AA{$aaid}{authcode};

    my $peek = $JP->peek_undo($aaid, $code);
    is_deeply([ @$peek{qw(masterid userid)} ], [ $MID, $UID ], "the page can say what the link is about");
    ok(!$JP->peek_undo($aaid, 'wrong'), "not with the wrong code");

    my ($ok, $why, $ru) = $JP->undo($aaid, $code);
    ok($ok, "undone") or diag($why);
    is_deeply(\@RESTORED, [[ $UID, 1, 'STORED-BYTES' ]], "the previous credential went back byte for byte");
    ok(!$MASTER->{undo}, "and its copy is gone");
    is(scalar @UNLINKED, 1, "the journal was unlinked");
    is($UNLINKED[0]{route}, 'pwundo', "by the undo route");
    is($UNLINKED[0]{masterid}, $MID, "from this keyring");
    is($UNLINKED[0]{u}->userid, $UID, "this journal");
    is_deeply(\@USED, [ $aaid ], "the token is spent");
    ok((grep { $_->{action} eq 'journal_password_undo' } @LOGGED), "and it is logged");
    my ($claim) = grep { $_->[0] =~ /^DELETE FROM master_pw_undo WHERE aaid=\? AND timeexpire > \?/ } @{ $MASTER->{did} };
    ok($claim, "the row was claimed with expiry in the predicate");

    ($ok, $why) = $JP->undo($aaid, $code);
    ok(!$ok, "a second use"); is($why, 'used', "is refused as used");
    is(scalar @RESTORED, 1, "and restores nothing");
}

note("an undo still restores the password after the link is gone");
{
    my $u = FakeU->new($UID);
    reset_world();
    $JP->change($MID, $u, 'newpass');
    my $aaid = $MASTER->{undo}{aaid};
    my $code = $AA{$aaid}{authcode};
    no warnings 'redefine';
    local *LJ::MasterAccount::Link::unlink_journal = sub { (0, 'notlinked') };
    my ($ok, $why) = $JP->undo($aaid, $code);
    ok($ok, "undone though there was no link left to end") or diag($why);
    is_deeply(\@RESTORED, [[ $UID, 1, 'STORED-BYTES' ]], "the previous credential went back");
}

note("an expired undo is refused even if the reaper has not run");
{
    my $u = FakeU->new($UID);
    reset_world();
    $JP->change($MID, $u, 'newpass');
    my $aaid = $MASTER->{undo}{aaid};
    my $code = $AA{$aaid}{authcode};
    $MASTER->{undo}{timeexpire} = $NOW - 1;
    ok(!$JP->peek_undo($aaid, $code), "not shown");
    my ($ok, $why) = $JP->undo($aaid, $code);
    ok(!$ok, "not performed"); is($why, 'expired', "expired");
    is(scalar @RESTORED, 0, "nothing restored"); is(scalar @UNLINKED, 0, "nothing unlinked");
}

note("a token of another kind opens nothing here");
{
    reset_world();
    my $aa = LJ::register_authaction($UID, 'validateemail', '');
    my ($ok, $why) = $JP->undo($aa->{aaid}, $aa->{authcode});
    ok(!$ok, "refused"); is($why, 'badtoken', "as a bad token");
}

note("the page: master-bound token on the target, step-up in the act, no journal session, no credential in the form");
{
    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/journalpassword.bml" or die $!; <$fh> };
    like($src, qr/check_form_auth\(\s*session => \$sess, token => \$POST\{master_auth\}, target => \$u->userid\)/,
         "the POST checks a master token bound to the journal");
    like($src, qr/form_auth\(session => \$sess, target => \$u->userid,\s*uri => '\/keyring\/journalpassword\.bml'\)/,
         "which the form was minted with");
    unlike($src, qr/LJ::form_auth\(\)|LJ::check_form_auth\(\)/, "and not the site-wide one");
    like($src, qr/stepup_verify\(/, "step-up is verified in the same POST");
    like($src, qr/\$step_up_ok->\(\)/, "before the change");
    unlike($src, qr/get_remote|LJ::Session|ljuser_cookie|set_remote/, "no journal session is consulted or made");
    unlike($src, qr/pwprev|SELECT|selectrow/, "the previous credential never reaches the page");
    like($src, qr/linked_users\(\$mid\)/, "only journals on this keyring are found");
    like($src, qr/run_hook\("bad_password"/, "the journal's own password rules apply");
}

note("the undo survives an unlink, and the reaper sweeps it on expiry");
{
    # The keyring set the new password, so it knows it: an unlink that
    # cleared the undo would let the keyring take the owner's way back away.
    my $link = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $link =~ /\nsub unlink_journal \{(.*?)\n\}/s;
    ok($fn, "found unlink_journal");
    unlike($fn // '', qr/master_pw_undo/, "no unlink route touches the outstanding undo");
    my $reap = do { local $/; open my $fh, "<", "$repo/bin/maint/master_reap.pl" or die $!; <$fh> };
    like($reap, qr/'master_pw_undo',\s*'timeexpire < UNIX_TIMESTAMP\(\)'/, "and the reaper sweeps expired rows");
}

1;
