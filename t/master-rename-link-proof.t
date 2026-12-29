# -*-perl-*-
#
# Taking a username another of your own journals holds, proven by the keyring.
#
# Two journals settled on one keyring may swap a name without the displaced
# journal's password: the keyring's owner re-authenticates on the keyring
# origin, which mints a one-shot proof naming both journals, and the rename
# page spends it. What this pins:
#
#   settled, not merely linked -- a pending link, or one still inside its
#   cooling-off, confers nothing, so a freshly linked stolen journal cannot
#   have its name swapped away before its owner reads the notice naming it;
#
#   strictly additive -- one more way to succeed, tried before the email
#   route and falling through to it whenever it does not apply;
#
#   no remote lockout -- nothing on this route reads the displaced journal's
#   password or touches its login counters, because the requester chooses
#   which journal that is.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Proof;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Rename;

my $MID = 7;
my $NOW = time();

package FakeU;
sub new { my ($c,$id,%o)=@_; bless { userid=>$id, user=>"j$id", vis=>1, person=>1, expunged=>0, %o }, $c }
sub userid { $_[0]{userid} }
sub user { $_[0]{user} }
sub is_visible { $_[0]{vis} }
sub is_person { $_[0]{person} }
sub is_expunged { $_[0]{expunged} }

package FakeDBH;
sub new { my ($c,%o)=@_; bless { links=>{}, proofs=>{}, sessions=>{}, sql=>[], %o }, $c }
sub err { 0 }
sub selectrow_hashref {
    my ($s,$sql,undef,@a)=@_; push @{$s->{sql}}, $sql;
    if ($sql =~ /FROM master_link WHERE userid=\?/) { my $l=$s->{links}{$a[0]}; return $l ? {%$l} : undef }
    if ($sql =~ /FROM master_proof WHERE proofhash=\? AND handoff_used=1/) {
        my $p=$s->{proofs}{$a[0]} or return undef; return $p->{handoff_used} ? {%$p} : undef }
    if ($sql =~ /FROM master_proof\s+WHERE proofhash=\? AND action=\? AND targets=\?/) {
        my $p=$s->{proofs}{$a[0]} or return undef;
        return undef unless $p->{action} eq $a[1] && $p->{targets} eq $a[2] && $p->{handoff_used} && $p->{timeexpire} > $a[3];
        return {%$p} }
    return undef;
}
sub selectrow_array {
    my ($s,$sql,undef,@a)=@_; push @{$s->{sql}}, $sql;
    if ($sql =~ /FROM master_session WHERE sessid=\?/) { return $s->{sessions}{$a[0]} ? 1 : 0 }
    return undef;
}
sub do {
    my ($s,$sql,undef,@a)=@_; push @{$s->{sql}}, $sql;
    if ($sql =~ /^DELETE FROM master_proof WHERE proofhash=\? AND action=\?/) {
        my $p=$s->{proofs}{$a[0]} or return 0;
        return 0 unless $p->{action} eq $a[1] && $p->{targets} eq $a[2] && $p->{handoff_used}
                     && $p->{timeexpire} > $a[3] && $p->{stepup} >= $a[4];
        delete $s->{proofs}{$a[0]}; return 1 }
    return 1;
}
package main;

our ($FAKE, %USERS, $HANDLE, @LOGGED, $CLEARED, @PWCHECK, @AUTHOK, @BADLOGIN);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_dbh = sub { $FAKE };
    *LJ::load_user = sub { $USERS{ $_[0] } };
    *LJ::canonical_username = sub { my $n = lc($_[0]//''); $n =~ s/[^a-z0-9_]//g; $n };
    *LJ::eurl = sub { $_[0] };
    *LJ::MasterAccount::Proof::current_handle = sub { $HANDLE };
    *LJ::MasterAccount::Proof::clear_cookie = sub { $CLEARED++ };
    *LJ::MasterAccount::Login::log_event = sub { my (undef,%e)=@_; push @LOGGED, \%e; 1 };
    *LJ::MasterAccount::clear_links_cache = sub { 1 };
    # the displaced journal's credential and login counters: none may be touched
    $INC{'LJ/Auth/Password.pm'} = 1;
    *LJ::Auth::Password::check = sub { push @PWCHECK, $_[1]; 0 };
    *LJ::auth_okay = sub { push @AUTHOK, $_[0]; 0 };
    *LJ::handle_bad_login = sub { push @BADLOGIN, $_[0]; 1 };
}
$LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";
my $R = 'LJ::MasterAccount::Rename';
require Digest::SHA;

my $settled = sub { { masterid => $_[0] // $MID, status => 'A', timelockout => $NOW - 3600 } };
sub world {
    my %o = @_;
    $FAKE = FakeDBH->new(sessions => { 55 => 1 });
    %USERS = ( j1 => FakeU->new(1), j2 => FakeU->new(2, %{ $o{tou} || {} }) );
    $FAKE->{links}{1} = exists $o{l1} ? $o{l1} : $settled->();
    $FAKE->{links}{2} = exists $o{l2} ? $o{l2} : $settled->();
    delete $FAKE->{links}{$_} for grep { !defined $FAKE->{links}{$_} } keys %{ $FAKE->{links} };
    $HANDLE = undef; @LOGGED = @PWCHECK = @AUTHOK = @BADLOGIN = (); $CLEARED = 0;
}
sub give_proof {
    my %o = @_;
    $HANDLE = 'H' x 32;
    $FAKE->{proofs}{ Digest::SHA::sha256_hex($HANDLE) } = {
        masterid => $o{masterid} // $MID, sessid => 55,
        action => $o{action} // 'rename_moveaway', targets => $o{targets} // '1,2',
        dest => 'x', stepup => $o{stepup} // 1, handoff_used => 1,
        timeexpire => $o{timeexpire} // $NOW + 300 };
}

note("settled means active AND past the cooling-off -- nothing less");
{
    world();
    is($R->settled_keyring($USERS{j1}), $MID, "active and past its window: settled");
    world(l1 => { masterid => $MID, status => 'P', timelockout => 0 });
    is($R->settled_keyring($USERS{j1}), 0, "a pending link is not");
    world(l1 => { masterid => $MID, status => 'A', timelockout => $NOW + 86400 });
    is($R->settled_keyring($USERS{j1}), 0, "an active link still inside its window is not");
    world(l1 => { masterid => $MID, status => 'A', timelockout => 0 });
    is($R->settled_keyring($USERS{j1}), 0, "a link with no window recorded is not");
    world(l1 => undef);
    is($R->settled_keyring($USERS{j1}), 0, "no link at all is not");
}

note("the route exists only for two settled journals on the SAME keyring");
{
    world();
    my $r = $R->route($USERS{j1}, 'j2');
    is($r->{masterid}, $MID, "both settled on one keyring: the route is there");
    like($r->{url}, qr{/keyring/rename\.bml\?journal=j1&name=j2$}, "pointing at the keyring page");
    ok(!$r->{handle}, "and nothing is spendable yet");

    my %cases = (
        "different keyrings"          => [ l2 => $settled->(8) ],
        "the displaced one unlinked"  => [ l2 => undef ],
        "the renaming one pending"    => [ l1 => { masterid => $MID, status => 'P', timelockout => 0 } ],
        "the displaced one cooling"   => [ l2 => { masterid => $MID, status => 'A', timelockout => $NOW + 60 } ],
        "the displaced one expunged"  => [ tou => { expunged => 1 } ],
        "the displaced one invisible" => [ tou => { vis => 0 } ],
        "the displaced one not a person" => [ tou => { person => 0 } ],
    );
    for my $why (sort keys %cases) {
        world(@{ $cases{$why} });
        is_deeply($R->route($USERS{j1}, 'j2'), {}, "no route: $why -- the old rules govern");
    }
    world();
    is_deeply($R->route($USERS{j1}, 'j1'), {}, "no route to a journal's own name");
    is_deeply($R->route($USERS{j1}, 'nobody'), {}, "or to a name nobody holds");

    no warnings 'redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    world();
    is_deeply($R->route($USERS{j1}, 'j2'), {}, "and none at all with keyrings off");
}

note("a proof is spendable only for exactly this verb, pair, keyring and re-authentication");
{
    world(); give_proof();
    ok($R->route($USERS{j1}, 'j2')->{handle}, "the matching proof is recognised");

    my %bad = (
        "another verb"          => [ action => 'autolink' ],
        "another pair"          => [ targets => '1,3' ],
        "another keyring"       => [ masterid => 8 ],
        "no re-authentication"  => [ stepup => 0 ],
        "expired"               => [ timeexpire => $NOW - 1 ],
    );
    for my $why (sort keys %bad) {
        world(); give_proof(@{ $bad{$why} });
        ok(!$R->route($USERS{j1}, 'j2')->{handle}, "not with $why");
    }
    world(); give_proof(); $FAKE->{sessions} = {};
    ok(!$R->route($USERS{j1}, 'j2')->{handle}, "nor once the keyring session that minted it is gone");
}

note("consuming re-proves everything, spends the proof once, and clears the cookie");
{
    world(); give_proof();
    my $row = $R->consume($USERS{j1}, $USERS{j2});
    ok($row, "spent");
    is($row->{masterid}, $MID, "naming the keyring");
    is($row->{sessid}, 55, "and the session that confirmed it");
    ok(!%{ $FAKE->{proofs} }, "the proof is gone");
    is($CLEARED, 1, "and so is the cookie");
    ok(!$R->consume($USERS{j1}, $USERS{j2}), "a second spend finds nothing");

    # a link that went back inside its window between the confirmation and the
    # act (a recovery re-arms them) takes the route away at the last moment
    world(); give_proof();
    $FAKE->{links}{2} = { masterid => $MID, status => 'A', timelockout => $NOW + 600 };
    ok(!$R->consume($USERS{j1}, $USERS{j2}), "refused if a link stopped being settled");
    ok(%{ $FAKE->{proofs} }, "and the proof is not spent by the refusal");

    world(); give_proof(stepup => 0);
    ok(!$R->consume($USERS{j1}, $USERS{j2}), "refused without re-authentication");
    my ($del) = grep { /^DELETE FROM master_proof/ } @{ $FAKE->{sql} };
    ok(!$del || $del =~ /stepup >= \?/, "and stepup is in the claim itself, not only the check");
}

note("nothing on this route touches the displaced journal's credential or counters");
{
    world(); give_proof();
    $R->route($USERS{j1}, 'j2');
    $R->consume($USERS{j1}, $USERS{j2});
    is(scalar @PWCHECK, 0, "its password is never checked");
    is(scalar @AUTHOK, 0, "auth_okay is never called");
    is(scalar @BADLOGIN, 0, "and no bad login is ever recorded against it");
}

note("both journals are logged, with the keyring and the session that confirmed it");
{
    world(); give_proof();
    my $row = $R->consume($USERS{j1}, $USERS{j2});
    $R->log_rename(proof => $row, u => $USERS{j1}, tou => $USERS{j2},
                   moved_from => 'j2', moved_to => 'ex_j2123',
                   renamed_from => 'j1', renamed_to => 'j2');
    my ($mv) = grep { $_->{action} eq 'rename_moveaway' } @LOGGED;
    my ($rn) = grep { $_->{action} eq 'rename' } @LOGGED;
    ok($mv && $rn, "one row each");
    is($mv->{userid}, 2, "the move-away row is the displaced journal's");
    is($rn->{userid}, 1, "the rename row is the renamed journal's");
    is_deeply([ @$mv{qw(actorid actortype sessid)} ], [ $MID, 'S', 55 ], "attributed to the keyring's session");
    like($mv->{detail}, qr/from=j2 to=ex_j2123 for=j1/, "naming what moved where, and why");
}

note("the rename page: one more arm, before the old ones, never instead of them");
{
    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/rename/use.bml" or die $!; <$fh> };
    my $arm_kr    = index($src, 'elsif ($kr->{handle})');
    my $arm_email = index($src, 'elsif (lc($tou->email_raw) eq lc($u->email_raw)');
    cmp_ok($arm_kr, '>', 0, "there is a keyring arm");
    cmp_ok($arm_email, '>', $arm_kr, "and it is tried before the email arm, which still exists");
    like($src, qr/LJ::Auth::Password->check\( \$tou, \$FORM\{'password'\} \)/, "the email arm is unchanged");
    # The page's own comments explain why it avoids these, so look at code only.
    (my $code = $src) =~ s/^\s*#.*\n//mg;
    unlike($code, qr/LJ::auth_okay|handle_bad_login/, "nothing on the page can lock the displaced journal");

    my ($offer) = $src =~ /(if \(\$ownership_refused && \$kr->\{url\}\) \{.*?\n        \})/s;
    ok($offer, "the keyring is offered where the old rules refuse");
    my $refusals = () = $src =~ /\$ownership_refused = 1;/g;
    is($refusals, 2, "and only for the two refusals that are about proving ownership");

    like($src, qr/opt_redir\), \(\$via_keyring \? \(\) : 'password'\)\);/,
         "no password rides in the form on the keyring route");
    my $spend = index($src, 'LJ::MasterAccount::Rename->consume($u, $tou)');
    my $move  = index($src, 'if ($tou && $move_away) {');
    cmp_ok($spend, '>', 0, "the proof is spent");
    cmp_ok($move, '>', $spend, "before anything is renamed");
    like($src, qr/LJ::MasterAccount::Rename->log_rename\(.*?if \$kr_proof;/s, "and the act is logged");
}

note("the keyring page re-establishes everything and asks the owner to prove it is them");
{
    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/rename.bml" or die $!; <$fh> };
    like($src, qr/require_session/, "a keyring session is required");
    like($src, qr/linked_users\(\$mid\)/, "only journals on this keyring are found");
    like($src, qr/\$route->\{masterid\} == \$mid/, "and both must be settled on this keyring, rechecked here");
    like($src, qr/check_form_auth\(\s*session => \$sess, token => \$POST\{master_auth\},\s*uri => '\/keyring\/rename\.bml', target => \$target\)/s,
         "the POST carries a master token bound to this page and this pair");
    my $su   = index($src, '$step_up_ok->()');
    my $mint = index($src, 'LJ::MasterAccount::Proof->mint(');
    cmp_ok($su, '>', 0, "the owner re-authenticates");
    cmp_ok($mint, '>', $su, "before anything is minted");
    like($src, qr/stepup\s*=> 1,/, "and the proof records that they did");
    my ($dest) = $src =~ /my \$dest = (.*?);\n/s;
    unlike($dest, qr/token/, "the rename token never goes into the proof or a URL");
}

note("what was typed survives the trip to the keyring, on www and nowhere else");
{
    our (%CACHE, @COOKIES, $COOKIEHDR);
    {
        no warnings 'redefine', 'once';
        *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
        *LJ::MemCache::set    = sub { $CACHE{$_[0]} = $_[1]; 1 };
        *LJ::MemCache::get    = sub { $CACHE{$_[0]} };
        *LJ::MemCache::delete = sub { delete $CACHE{$_[0]}; 1 };
        *LJ::Session::set_cookie = sub { push @COOKIES, { @_ } ; 1 };
        *LJ::rand_chars = sub { 'S' x $_[0] };
        package FakeReq; sub new { bless {}, shift } sub headers_in { { Cookie => $main::COOKIEHDR } }
        package main;
        *Apache2::RequestUtil::request = sub { FakeReq->new };
    }
    world();
    my %form = (token => 'abc123def4567890', opt_redir => 1, opt_delfriends => 0,
                password => 'must-not-be-kept', newuser => 'j2', userid => 1);
    my $h = $R->stash_form($USERS{j1}, 'j2', \%form);
    is($h, 'S' x 32, "stashed under a random handle");
    my ($c) = grep { exists $_->{'__Host-ijrename'} } @COOKIES;
    ok($c, "in a host-only cookie");
    ok($c->{http_only} && $c->{secure}, "HttpOnly and Secure");
    my $st = $CACHE{"ma:renamestash:$h"};
    is($st->{form}{token}, 'abc123def4567890', "the token is kept");
    is($st->{form}{opt_redir}, 1, "and the options");
    ok(!exists $st->{form}{password}, "but never a password");

    $COOKIEHDR = "other=1; __Host-ijrename=$h";
    is_deeply($R->restore_form($USERS{j1}, 'j2'),
              { token => 'abc123def4567890', opt_redir => 1, opt_delfriends => 0 },
              "put back for the same journal and the same name");
    ok(!$R->restore_form($USERS{j2}, 'j2'), "not for a different journal");
    ok(!$R->restore_form($USERS{j1}, 'j9'), "not for a different name");
    $COOKIEHDR = "__Host-ijrename=" . ('X' x 32);
    ok(!$R->restore_form($USERS{j1}, 'j2'), "not for a different browser");
    $COOKIEHDR = "__Host-ijrename=$h";
    $R->clear_stash();
    ok(!$CACHE{"ma:renamestash:$h"}, "and gone once the rename is done");

    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/rename/use.bml" or die $!; <$fh> };
    my ($go) = $src =~ /(if \(\$FORM\{'keyring'\} && !%err\) \{.*?\n    \})/s;
    ok($go, "the keyring control submits the form");
    like($go, qr/stash_form\(\$u, \$newuser, \\%FORM\)/, "which stashes what was typed");
    like($go, qr/BML::redirect\(\$kr0->\{url\}\)/, "then goes to the keyring");
    my $stash_at = index($src, "if (\$FORM{'keyring'} && !%err)");
    my $token_at = index($src, 'if ($FORM{\'token\'} =~');
    cmp_ok($stash_at, '<', $token_at, "before the token is checked, so it can be fetched later");
    like($src, qr/restore_form\(\s*\$u, LJ::canonical_username\(\$FORM\{'newuser'\}\)\)/, "and it is restored on return");
    like($src, qr/clear_stash\(\)/, "and cleared once done");

    my ($offer) = $src =~ /(if \(\$ownership_refused && \$kr->\{url\}\) \{.*?\n        \})/s;
    my $invisible = index($offer, "position:absolute;left:-9999px");
    my $button    = index($offer, "name='keyring'");
    cmp_ok($invisible, '>', 0, "an invisible Proceed");
    cmp_ok($button, '>', $invisible, "comes before the keyring button, so Enter still means Proceed");
}

note("the live check asks the same function");
{
    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/tools/endpoints/renamecheck.bml" or die $!; <$fh> };
    like($src, qr/LJ::MasterAccount::Rename->route\(\$u, \$cand\)/, "so the two cannot disagree");
}

1;
