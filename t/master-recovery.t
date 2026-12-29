# -*-perl-*-
#
# Recovering a keyring nobody can sign in to.
#
# The strength is in the outcome, not the proof. Releasing gives whoever
# forced it nothing at all -- no journals, no keyring, no passwords -- so the
# safe path survives its own proof being beaten, which no proof can say of
# itself. Keeping the keyring is the outcome worth attacking, so it asks for
# the phrase, the second factor and the journals' own passwords on top.
#
# Neither waits. The protection for the journals is behind the act rather than
# in front of it: each is told afterwards and handed a link that takes it off,
# and their links go back inside the cooling-off window so the keyring cannot
# change their passwords while that offer stands. An offer to leave is worth
# nothing if the thing you are leaving can lock you out first.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Link;
require LJ::MasterAccount::Recovery;
require LJ::MasterAccount::TwoFactor;
require LJ::MasterAccount::Throttle;

my $MID  = 7;
my $NOW  = time();
my $COOLOFF = 7 * 86400;

package FakeU;
sub new { my ($c,$id,%o)=@_; bless { userid=>$id, %o }, $c }
sub userid { $_[0]{userid} }
sub user { $_[0]{name} || "j" . $_[0]{userid} }
sub email_raw { "j" . $_[0]{userid} . '@example.test' }

package FakeDBH;
sub new { my ($c,%o)=@_; bless { rec=>undef, today=>0, from_ip=>0, sql=>[], did=>[], relocked=>[], next=>500, %o }, $c }
sub err { 0 }
sub selectrow_array {
    my ($s,$sql,undef,@a)=@_;
    push @{$s->{sql}}, $sql;
    return $s->{today}   if $sql =~ /masterid=\? AND action='recovery_request'/;
    return $s->{from_ip} if $sql =~ /ip=\? AND action='recovery_request'/;
    return undef;
}
sub selectrow_hashref {
    my ($s,$sql,undef,@a)=@_;
    push @{$s->{sql}}, $sql;
    if ($sql =~ /FROM master_recovery WHERE aaid=\?/) {
        my $r = $s->{rec} or return undef;
        return $r->{aaid} == $a[0] ? { %$r } : undef;
    }
    return undef;
}
sub do {
    my ($s,$sql,undef,@a)=@_;
    push @{$s->{sql}}, $sql; push @{$s->{did}}, [$sql,@a];
    if ($sql =~ /^DELETE FROM master_recovery WHERE masterid=\? AND cancelaa=\?/) {
        my $r=$s->{rec}; return 0 unless $r && $r->{masterid}==$a[0] && $r->{cancelaa}==$a[1];
        $s->{rec}=undef; return 1;
    }
    if ($sql =~ /^DELETE FROM master_recovery WHERE masterid=\?/) {
        my $r=$s->{rec}; return 0 unless $r && $r->{masterid}==$a[0]; $s->{rec}=undef; return 1;
    }
    if ($sql =~ /^DELETE FROM master_recovery WHERE recid=\? AND aaid=\? AND timeexpire > \?/) {
        my $r=$s->{rec} or return 0;
        return 0 unless $r->{recid}==$a[0] && $r->{aaid}==$a[1] && $r->{timeexpire} > $a[2];
        $s->{rec}=undef; return 1;
    }
    if ($sql =~ /^UPDATE master_link SET timelockout=\?/) {
        push @{ $s->{relocked} }, { until => $a[0], masterid => $a[1], userid => $a[2] };
        return 1;
    }
    if ($sql =~ /^INSERT INTO master_recovery/) {
        my @c = qw(masterid mode aaid cancelaa ip timecreate timeexpire);
        $s->{rec} = { recid => $s->{next}++, map { $c[$_] => $a[$_] } 0..$#c };
        $s->{mysql_insertid} = $s->{rec}{recid};
        return 1;
    }
    return 1;
}
package main;

our ($FAKE, %ACCT, @LINKED, %AA, @USED, @LOGGED, @NOTICES, @OWNERMAIL,
     @DELETED, @PWSET, $PHRASE_OK, $HAS_PHRASE, $TOTP_OK, $NEXTAA, %AUTH_OK, @DESTROYED,
     $LOCKED, @THROTTLED);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled      = sub { 1 };
    *LJ::MasterAccount::_db          = sub { $FAKE };
    *LJ::MasterAccount::load         = sub { $ACCT{$_[1]} };
    *LJ::MasterAccount::linked_users = sub { [ @LINKED ] };
    *LJ::MasterAccount::set_password = sub { push @PWSET, $_[2]; 1 };
    *LJ::MasterAccount::clear_acct_cache = sub { 1 };
    *LJ::MasterAccount::clear_links_cache = sub { 1 };
    *LJ::MasterAccount::clear_recovery_cache = sub { 1 };
    *LJ::MasterAccount::delete_account = sub {
        my (undef,$mid,%a)=@_; push @DELETED, [$mid,\%a]; (1, { released => scalar @LINKED }) };
    *LJ::MasterAccount::Login::log_event = sub { my (undef,%e)=@_; push @LOGGED, \%e; 1 };
    *LJ::MasterAccount::Link::send_notice = sub {
        my (undef,$mid,$u,$ev,$vars,%o)=@_;
        push @NOTICES, { uid=>$u->userid, event=>$ev, vars=>{%$vars}, opts=>{%o} }; 1 };
    *LJ::MasterAccount::Recovery::_mail_master = sub {
        my (undef,$to,$ev,$vars)=@_; push @OWNERMAIL, { to=>$to, event=>$ev, vars=>{%$vars} } };
    *LJ::MasterAccount::Recovery::has_phrase = sub { $HAS_PHRASE };
    *LJ::MasterAccount::Recovery::verify = sub { $PHRASE_OK ? (1) : (0,'wrong') };
    *LJ::MasterAccount::Recovery::set_phrase = sub { "acorn badge cedar delta ember frost" };
    *LJ::MasterAccount::TwoFactor::verify_totp = sub { $TOTP_OK };
    *LJ::MasterAccount::Throttle::check          = sub { { locked => $LOCKED } };
    *LJ::MasterAccount::Throttle::record_failure = sub { push @THROTTLED, [ @_[1,2] ]; 1 };
    *LJ::MasterAccount::TwoFactor::verify_recovery = sub { 0 };
    *LJ::MasterAccount::TwoFactor::verify_email_code = sub { 0 };
    *LJ::MasterAccount::TwoFactor::revoke_all_devices = sub { 1 };
    *LJ::MasterAccount::Session::destroy_all = sub { push @DESTROYED, $_[1]; 1 };
    *LJ::register_authaction = sub {
        my ($uid,$action,$arg)=@_; my $id=$NEXTAA++;
        $AA{$id} = { aaid=>$id, userid=>$uid, action=>$action, arg1=>$arg,
                     authcode=>"c$id", used=>'N' }; return $AA{$id} };
    *LJ::is_valid_authaction = sub { my ($id,$c)=@_; my $a=$AA{$id} or return undef;
                                     $a->{authcode} eq $c ? $a : undef };
    *LJ::mark_authaction_used = sub { push @USED, $_[0]; $AA{$_[0]}{used}='Y'; 1 };
    *LJ::auth_okay = sub { my ($u,$pw)=@_; ($AUTH_OK{$u->user}//'') eq $pw ? 1 : 0 };
    *LJ::canonical_username = sub { my $n = lc($_[0]//''); $n =~ s/[^a-z0-9_]//g; $n };
    *LJ::trim = sub { my $x = $_[0]//''; $x =~ s/^\s+|\s+$//g; $x };
}
$LJ::MASTER_LINK_COOLOFF  = $COOLOFF;
$LJ::MASTER_RECOVERY_TTL  = 14*86400;
$LJ::MASTER_RECOVERY_MAX_PER_DAY = 3;
$LJ::MASTER_RECOVERY_MAX_PER_IP  = 10;
$LJ::MASTER_RECOVERY_KEEP_JOURNALS = 3;
$LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";
my $R = 'LJ::MasterAccount::Recovery';

sub reset_world {
    my %o = @_;
    $FAKE = FakeDBH->new(today => $o{today} || 0, from_ip => $o{from_ip} || 0);
    %ACCT = ($MID => { masterid=>$MID, email=>'owner@example.test', status=>'A',
                       email_status=>($o{email_status} || 'A'),
                       twofa_mode=>($o{twofa} || 'N') });
    @LINKED = map { FakeU->new(90+$_) } 1 .. (exists $o{journals} ? $o{journals} : 4);
    %AUTH_OK = map { $_->user => "pw" . $_->userid } @LINKED;
    %AA=(); @USED=@LOGGED=@NOTICES=@OWNERMAIL=@DELETED=@PWSET=@DESTROYED=();
    $NEXTAA=100; $PHRASE_OK=1; $HAS_PHRASE=$o{phrase}//0; $TOTP_OK=1; $LOCKED=0; @THROTTLED=();
}

note("a request tells the keyring's own address and nobody else");
{
    reset_world(journals => 3);
    my ($ok, $rec) = $R->request($MID, mode => 'R', ip => '10.0.0.1');
    ok($ok, "opened") or diag($rec);
    is($FAKE->{rec}{mode}, 'R', "in release mode");
    cmp_ok($FAKE->{rec}{timeexpire}, '>', time(), "with a deadline for following the link");
    ok(!exists $FAKE->{rec}{timeready}, "and no hold -- it completes when the link is followed");

    is(scalar @NOTICES, 0, "the journals are NOT warned in advance");
    is(scalar @OWNERMAIL, 1, "only the keyring's own address is written to");
    is($OWNERMAIL[0]{to}, 'owner@example.test', "at its confirmed address");
    is($OWNERMAIL[0]{event}, 'recovery_release_owner', "with the owner's version");
    like($OWNERMAIL[0]{vars}{confirm}, qr/recover\.bml/, "carrying the link that completes it");
    like($OWNERMAIL[0]{vars}{cancel}, qr/mode=cancel/, "and one that cancels it");

    my ($log) = grep { $_->{action} eq 'recovery_request' } @LOGGED;
    ok($log, "logged"); is($log->{actortype}, 'Y', "as an unauthenticated act");
}

note("an unconfirmed address cannot start one");
{
    reset_world(email_status => 'N');
    my ($ok, $why) = $R->request($MID);
    ok(!$ok, "refused"); is($why, 'unverified', "the address was never proven");
    is(scalar @OWNERMAIL, 0, "and nothing was sent");
}

note("requests are throttled, per keyring and per address");
{
    reset_world(today => 3);
    my ($ok,$why) = $R->request($MID, ip => '10.0.0.1');
    ok(!$ok, "three today is enough"); is($why, 'ratelimit', "for one keyring");
    reset_world(from_ip => 10);
    ($ok,$why) = $R->request($MID, ip => '10.0.0.1');
    ok(!$ok, "and ten is enough"); is($why, 'ratelimit', "from one address");
    is(scalar @NOTICES, 0, "a throttled request mails nobody");
}

note("following the link completes it there and then");
{
    reset_world();
    my (undef, $rec) = $R->request($MID);
    ok($R->peek($rec->{aaid}, $rec->{authcode}), "the link is recognised");
    my ($ok) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok($ok, "and completes immediately -- nobody is told to come back in a week");
}

note("release: the journals go free and the keyring is deleted");
{
    reset_world(journals => 5);
    my (undef, $rec) = $R->request($MID);
    my ($ok, $sum) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok($ok, "completed") or diag($sum);
    is($sum->{mode}, 'R', "in release mode");
    is($sum->{released}, 5, "every journal");
    is($DELETED[0][0], $MID, "the keyring is deleted");
    is($DELETED[0][1]{recovery}, 1, "as a recovery, so it is logged as one");
    is_deeply(\@USED, [ $rec->{aaid} ], "the token is spent");
    ok((grep { $_->{action} eq 'recovery_release' } @LOGGED), "and it is logged");
    ok(!$FAKE->{rec}, "the request is gone");

    my ($ok2, $why2) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok(!$ok2, "a second use"); is($why2, 'badtoken', "is refused");
}

note("release asks for nothing, because it is worth nothing to take");
{
    reset_world(journals => 4, phrase => 1, twofa => 'T');
    my (undef, $rec) = $R->request($MID, mode => 'R');
    $PHRASE_OK = 0; $TOTP_OK = 0;      # neither is even consulted
    my ($ok, $sum) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok($ok, "released without phrase or code") or diag($sum);
    is(scalar @PWSET, 0, "and no password was set on anything");
}

note("keep: the phrase, the second factor and the journals are all required");
{
    my $setup = sub {
        reset_world(journals => 5, phrase => 1, twofa => 'T');
        my (undef, $rec) = $R->request($MID, mode => 'K');
        return $rec;
    };
    my @good = map { { user => $_->user, password => "pw" . $_->userid } } @LINKED[0..2];

    my $rec = $setup->(); $PHRASE_OK = 0;
    my ($ok,$why) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'wrong', code=>'111111', password=>'newpassword', journals=>\@good);
    ok(!$ok, "a wrong phrase"); is($why, 'badphrase', "stops it");

    $rec = $setup->(); $TOTP_OK = 0;
    ($ok,$why) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'000000', password=>'newpassword', journals=>\@good);
    ok(!$ok, "a wrong code"); is($why, 'bad2fa', "stops it");
    is(scalar @THROTTLED, 1, "and counts against the keyring's sign-in throttle");
    is($THROTTLED[0][0], $MID, "for this keyring");

    # The code is the one proof with no cap of its own, so a locked pair is
    # refused before it is even tried -- the right code included.
    $rec = $setup->(); $LOCKED = 1;
    ($ok,$why) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'newpassword', journals=>\@good);
    ok(!$ok, "a throttled pair"); is($why, 'throttled', "is refused even with the right code");
    $LOCKED = 0;

    $rec = $setup->();
    my %e;
    ($ok,$why,%e) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'newpassword',
        journals=>[ { user=>$LINKED[0]->user, password=>'nope' } ]);
    ok(!$ok, "journals not proven"); is($why, 'badjournals', "stops it");
    is($e{need}, 3, "three were needed"); is($e{proven}, 0, "none were proven");

    # the same journal three times is one journal
    $rec = $setup->();
    ($ok,$why,%e) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'newpassword',
        journals=>[ (@good[0]) x 3 ]);
    ok(!$ok, "the same journal three times"); is($e{proven}, 1, "counts once");

    # a journal that is not on this keyring does not count either
    $rec = $setup->();
    ($ok,$why,%e) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'newpassword',
        journals=>[ @good[0,1], { user=>'stranger', password=>'pw1' } ]);
    ok(!$ok, "a journal from elsewhere"); is($e{proven}, 2, "does not count");

    $rec = $setup->();
    ($ok,$why) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'short', journals=>\@good);
    ok(!$ok, "a weak new password"); is($why, 'badpassword', "stops it");

    ok(!scalar @PWSET, "none of those set a password");
    ok(!scalar @DELETED, "and none of them deleted anything");
}

note("keep: everything else that could open the keyring is removed");
{
    reset_world(journals => 5, phrase => 1, twofa => 'T');
    my (undef, $rec) = $R->request($MID, mode => 'K');
    my @good = map { { user => $_->user, password => "pw" . $_->userid } } @LINKED[0..2];
    my ($ok, $sum) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'a new password', journals=>\@good);
    ok($ok, "taken back") or diag($sum);
    is($sum->{mode}, 'K', "in keep mode");
    is_deeply(\@PWSET, ['a new password'], "the new password is set");
    is_deeply(\@DESTROYED, [$MID], "every session is destroyed");
    my $sql = join "\n", @{ $FAKE->{sql} };
    like($sql, qr/DELETE FROM master_identity WHERE masterid=\?/, "providers removed");
    like($sql, qr/DELETE FROM master_passkey\s+WHERE masterid=\?/, "passkeys removed");
    like($sql, qr/UPDATE master_account SET twofa_mode='N'/, "two-factor turned off");
    like($sql, qr/DELETE FROM master_totp_recovery_codes/, "and its recovery codes cleared");
    is(scalar @DELETED, 0, "the keyring itself survives");
    ok($sum->{phrase}, "and a new recovery phrase is issued, since the old one is compromised");
}

note("release tells the journals afterwards, since there is nothing left to offer");
{
    reset_world(journals => 3);
    my (undef, $rec) = $R->request($MID, mode => 'R');
    my ($ok) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok($ok, "released");
    is(scalar @NOTICES, 3, "each journal that was on it is told");
    is($NOTICES[0]{event}, 'recovery_released', "that it came off");
    ok(!$NOTICES[0]{opts}{current_only}, "to every address each could recover to");
    ok(!$NOTICES[0]{vars}{aaid}, "with no way off offered -- they are already off");
}

note("keep offers every journal a way off, and makes the offer real");
{
    reset_world(journals => 4, phrase => 1, twofa => 'T');
    my (undef, $rec) = $R->request($MID, mode => 'K');
    my @good = map { { user => $_->user, password => "pw" . $_->userid } } @LINKED[0..2];
    my ($ok, $sum) = $R->complete($rec->{aaid}, $rec->{authcode},
        phrase=>'right', code=>'111111', password=>'a new password', journals=>\@good);
    ok($ok, "taken back") or diag($sum);
    is($sum->{offered}, 4, "every journal was offered a way off");

    is(scalar @NOTICES, 4, "and told");
    is($NOTICES[0]{event}, 'recovery_detach', "that the keyring changed hands");
    ok(!$NOTICES[0]{opts}{current_only}, "at every address each could recover to");
    ok($NOTICES[0]{vars}{aaid}, "each carrying its own token");
    is($NOTICES[0]{vars}{days}, 7, "and how long it lasts");
    my %tok; $tok{ $_->{vars}{aaid} }++ for @NOTICES;
    is(scalar keys %tok, 4, "a different token per journal -- one journal, one use");
    for my $n (@NOTICES) {
        my $aa = $AA{ $n->{vars}{aaid} };
        is($aa->{action}, 'keyringunlink', "the ordinary emailed unlink, not a new mechanism");
        is($aa->{arg1}, $MID, "naming this keyring");
        is($aa->{userid}, $n->{uid}, "and keyed on that journal");
    }

    # the offer is only real if the keyring cannot lock them out during it
    is(scalar @{ $FAKE->{relocked} }, 4, "every link went back inside the cooling-off window");
    for my $r (@{ $FAKE->{relocked} }) {
        cmp_ok($r->{until}, '>', time() + $COOLOFF - 60, "for the full window");
        is($r->{masterid}, $MID, "on this keyring");
    }
    my $sql = join "\n", @{ $FAKE->{sql} };
    like($sql, qr/UPDATE master_link SET timelockout=\? WHERE masterid=\? AND userid=\? AND status='A'/,
         "and only on its own active links");
    ok((grep { $_->{action} eq 'recovery_detach_offer' } @LOGGED), "the offer is logged");
}

note("the window that makes the offer real is the one 6.8 already refuses inside");
{
    my $jp = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/JournalPassword.pm" or die $!; <$fh> };
    my ($may) = $jp =~ /(sub may_change \{.*?\n\})/s;
    like($may, qr/time\(\) < \$link->\{timelockout\}/,
         "a journal password change is refused while timelockout is ahead");
    my $link = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $link =~ /(sub unlink_journal \{.*?\n\})/s;
    like($fn, qr/time\(\) >= \$link->\{timelockout\}/,
         "and the emailed unlink is valid for exactly that same window");
}

note("a keyring with fewer journals is not asked for more than it has");
{
    is($R->keep_journals_needed(0), 0, "none to prove");
    is($R->keep_journals_needed(1), 1, "one journal, one proof");
    is($R->keep_journals_needed(2), 2, "two, two");
    is($R->keep_journals_needed(3), 3, "three, three");
    is($R->keep_journals_needed(19), 3, "and nineteen still means three");
}

note("the veto works from any of those notices, with nothing else");
{
    reset_world();
    my (undef, $rec) = $R->request($MID);
    my ($ok) = $R->cancel($rec->{cancelaa}, $rec->{cancelcode});
    ok($ok, "cancelled");
    ok(!$FAKE->{rec}, "the request is gone");
    ok((grep { $_->{action} eq 'recovery_cancel' && $_->{detail} eq 'link' } @LOGGED), "logged");
    $FAKE->{rec} = undef;
    my ($ok2) = $R->complete($rec->{aaid}, $rec->{authcode});
    ok(!$ok2, "and it can no longer be completed");

    # the completing token is not a cancelling token and vice versa
    reset_world();
    (undef, $rec) = $R->request($MID);
    my ($no, $why) = $R->cancel($rec->{aaid}, $rec->{authcode});
    ok(!$no, "the completion token cannot cancel"); is($why, 'badtoken', "wrong kind");
}

note("signing in cancels it outright");
{
    reset_world();
    my (undef, $rec) = $R->request($MID);
    ok($R->cancel_for_signin($MID), "a successful sign-in cancels");
    ok(!$FAKE->{rec}, "the request is gone");
    ok((grep { $_->{action} eq 'recovery_cancel' && $_->{detail} eq 'signin' } @LOGGED), "logged as such");
    ok(!$R->cancel_for_signin($MID), "and there is nothing left to cancel");

    my $login = do { local $/; open my $fh,"<","$repo/cgi-bin/LJ/MasterAccount/Login.pm" or die $!; <$fh> };
    my ($fn) = $login =~ /(sub _finish_login \{.*?\n\})/s;
    like($fn, qr/Recovery->cancel_for_signin/, "and every successful sign-in goes through that");
}

note("a second request replaces the first");
{
    reset_world();
    my (undef, $one) = $R->request($MID, mode => 'R');
    my (undef, $two) = $R->request($MID, mode => 'K');
    isnt($two->{aaid}, $one->{aaid}, "a new token");
    is($FAKE->{rec}{mode}, 'K', "and the newer mode");
    is($FAKE->{rec}{aaid}, $two->{aaid}, "only one row, the new one");
}

note("the page never says whether an address has a keyring");
{
    my $src = do { local $/; open my $fh,"<","$repo/htdocs/keyring/recover.bml" or die $!; <$fh> };
    my ($ask) = $src =~ /(# --- asking for one.*?)\n    \$body \.= "<\?h1 \$ML\{'\.head'\}/s;
    ok($ask, "found the request branch");
    like($ask, qr/\$ML\{'\.sent\.head'\}/, "one answer");
    unlike($ask, qr/else\s*\{[^}]*error/s, "and no other");
    like($ask, qr/if \$acct;/, "the request only happens when there is a keyring, silently");
    my $txt = do { local $/; open my $fh,"<","$repo/htdocs/keyring/recover.bml.text" or die $!; <$fh> };
    like($txt, qr/^\.sent\.text=If that address has a keyring/m, "and the wording commits to nothing");
    # completion is POST-only; a mail client prefetching the link must not act
    like($src, qr/if \(LJ::did_post\(\)\) \{/, "completing needs a POST");
}

note("the cancel link does nothing until its button is pressed");
{
    # Mail scanners open every link in a message. A cancel that acted on GET
    # would quietly kill recovery for anyone behind one.
    my $src = do { local $/; open my $fh,"<","$repo/htdocs/keyring/recover.bml" or die $!; <$fh> };
    my ($cancel) = $src =~ /(if \(\$mode eq 'cancel'\) \{.*?\n    \})\n/s;
    ok($cancel, "found the cancel branch");
    my $act  = index($cancel // '', 'Recovery->cancel(');
    my $post = index($cancel // '', 'LJ::did_post()');
    ok($post >= 0 && $act > $post, "cancel() is reached only inside the POST branch");
    like($cancel // '', qr/check_form_auth/, "behind the form token");
    like($cancel // '', qr/html_hidden\(mode => 'cancel'/, "and a GET shows a form that posts back");
}

note("a keep for a keyring on emailed codes can ask for one");
{
    my $src = do { local $/; open my $fh,"<","$repo/htdocs/keyring/recover.bml" or die $!; <$fh> };
    like($src, qr/\$can_email = \$req && \$req->\{twofa\}\s*&& LJ::MasterAccount::TwoFactor->email_factor_on\(\$rec->\{masterid\}\)/,
         "offered only when email is one of the keyring's factors");
    like($src, qr/\$POST\{sendcode\}.*?send_email_code\(\$rec->\{masterid\}\)/s,
         "and sends to this request's keyring");
    like($src, qr/position:absolute;left:-9999px.*?if \$can_email;\s*\$body \.= "<table/s,
         "with an invisible Keep first, so Enter still means Keep");
}

1;
