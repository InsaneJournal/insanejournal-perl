# -*-perl-*-
#
# The recovery phrase: six words, shown once, hashed like a password, and
# what the owner gives support to prove a keyring is theirs when every other
# credential is gone. It is not a way in. Support's check is logged every
# time and locks after too many failures in a day, since a phrase this short
# must not be guessable through the tool.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Recovery;

my $MID = 7;

package FakeDBH;
sub new { bless { rows => {}, fails => 0, sql => [] }, shift }
sub err { 0 }
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /^INSERT INTO master_password \(masterid, version, password, recovery\)/) {
        my ($mid, $ver, $rec) = @a;
        my $row = $s->{rows}{$mid} ||= { password => '', totp_secret => 'TOTP' };
        # ON DUPLICATE KEY UPDATE recovery only: nothing else on the row moves
        $row->{recovery} = $rec;
        return 1;
    }
    return 1;
}
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    return $s->{fails} if $sql =~ /COUNT\(\*\) FROM master_log/ && $sql =~ /support_verify/;
    if ($sql =~ /SELECT recovery FROM master_password/) { my $r = $s->{rows}{$a[0]}; return $r ? $r->{recovery} : undef }
    if ($sql =~ /SELECT 1 FROM master_password .* recovery IS NOT NULL/) {
        my $r = $s->{rows}{$a[0]}; return ($r && defined $r->{recovery} && length $r->{recovery}) ? 1 : undef;
    }
    return undef;
}
package main;

our ($FAKE, @LOGGED, @IRAND);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::_db     = sub { $FAKE };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %e) = @_; push @LOGGED, \%e; 1 };
    # The real hashing needs the site's crypto stack; a reversible stand-in
    # keeps the shape (hash on the way in, compare on the way out).
    $INC{'LJ/Auth/Password.pm'} = 1;
    *LJ::Auth::Password::hash_password = sub { "H<$_[1]>" };
    *LJ::Auth::Password::token_matches = sub { my (undef, $stored, $given) = @_; defined $stored && $stored eq "H<$given>" ? 1 : 0 };
    $INC{'Math/Random/Secure.pm'} = 1;
    *LJ::MemCache::get = sub { $main::CACHE{$_[0]} };
    *LJ::MemCache::set = sub { $main::CACHE{$_[0]} = $_[1]; 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *Math::Random::Secure::irand = sub { @IRAND ? shift @IRAND : int(rand($_[0])) };
}
$LJ::MASTER_SUPPORT_VERIFY_MAX_PER_DAY = 10;
my $R = 'LJ::MasterAccount::Recovery';

note("the wordlist is fit for reading out loud");
{
    my %seen;
    my @dupes = grep { $seen{$_}++ } @LJ::MasterAccount::Recovery::WORDS;
    is(scalar @dupes, 0, "no word twice") or diag("@dupes");
    my @bad = grep { !/^[a-z]{4,8}$/ } @LJ::MasterAccount::Recovery::WORDS;
    is(scalar @bad, 0, "every word is 4-8 plain lowercase letters") or diag("@bad");
    cmp_ok(scalar @LJ::MasterAccount::Recovery::WORDS, '>=', 300, "and there are enough of them");
}

note("a phrase is six words from the list, drawn from the CSPRNG");
{
    @IRAND = (0, 1, 2, 3, 4, 5);
    my $p = $R->generate;
    my @w = split / /, $p;
    is(scalar @w, 6, "six words");
    is_deeply(\@w, [ @LJ::MasterAccount::Recovery::WORDS[0..5] ], "each drawn by index from the secure generator");
}

note("normalising forgives how it was typed");
{
    is($R->normalise("Apple-River  STONE\ncloud, tiger. wagon"), "apple river stone cloud tiger wagon", "case, hyphens, punctuation and spacing");
    is($R->normalise(undef), '', "and nothing is nothing");
}

note("setting a phrase stores only a hash, on the credential row, without touching the rest of it");
{
    $FAKE = FakeDBH->new; @LOGGED = (); @IRAND = ();
    $FAKE->{rows}{$MID} = { password => 'PW', totp_secret => 'TOTP' };
    ok(!$R->has_phrase($MID), "none to begin with");
    my $phrase = $R->set_phrase($MID, sessid => 4);
    like($phrase, qr/^([a-z]+ ){5}[a-z]+$/, "the plaintext comes back once");
    is($FAKE->{rows}{$MID}{recovery}, "H<$phrase>", "what is stored is the hash of the normalised phrase");
    is($FAKE->{rows}{$MID}{password}, 'PW', "the password is untouched");
    is($FAKE->{rows}{$MID}{totp_secret}, 'TOTP', "and so is the authenticator");
    ok($R->has_phrase($MID), "now there is one");
    is($LOGGED[0]{action}, 'recovery_phrase_set', "and it is logged");
    is($LOGGED[0]{sessid}, 4, "from this session");

    $FAKE = FakeDBH->new;
    my $p2 = $R->set_phrase(99);
    ok($p2, "a keyring with no credential row at all gets one");
    is($FAKE->{rows}{99}{recovery}, "H<$p2>", "holding the phrase");
}

note("support's check: right, wrong, typed differently, and logged each time");
{
    $FAKE = FakeDBH->new; @LOGGED = ();
    my $phrase = $R->set_phrase($MID);
    @LOGGED = ();
    my ($ok) = $R->verify($MID, $phrase, actorid => 500);
    ok($ok, "the phrase matches");
    ($ok) = $R->verify($MID, uc($phrase) =~ s/ /-/gr, actorid => 500);
    ok($ok, "however it was typed");
    my ($no, $why) = $R->verify($MID, "wrong words here one two three", actorid => 500);
    ok(!$no, "a wrong phrase does not"); is($why, 'wrong', "and says so");
    is(scalar @LOGGED, 3, "three checks, three log lines");
    is_deeply([ map { $_->{detail} } @LOGGED ], [ 'ok', 'ok', 'fail' ], "each with its outcome");
    is_deeply([ map { [ $_->{actorid}, $_->{actortype}, $_->{action} ] } @LOGGED ],
              [ ([ 500, 'P', 'support_verify' ]) x 3 ], "attributed to the agent as support");
    ok($R->recently_verified($MID, 500), "a match opens the journal list to that agent");
    ok(!$R->recently_verified($MID, 501), "and to no one else");
    ok(!$R->recently_verified(8, 500), "nor for another keyring");
}

note("no phrase, and too many failures");
{
    $FAKE = FakeDBH->new; @LOGGED = ();
    my ($ok, $why) = $R->verify($MID, "anything at all", actorid => 500);
    ok(!$ok, "a keyring without a phrase"); is($why, 'nophrase', "cannot be checked");
    is(scalar @LOGGED, 0, "and that is not an attempt");

    my $phrase = $R->set_phrase($MID); @LOGGED = ();
    $FAKE->{fails} = 10;
    ($ok, $why) = $R->verify($MID, $phrase, actorid => 500);
    ok(!$ok, "after ten failures today even the right phrase"); is($why, 'ratelimit', "is refused");
    is(scalar @LOGGED, 0, "without being compared");
    $FAKE->{fails} = 9;
    ($ok) = $R->verify($MID, $phrase, actorid => 500);
    ok($ok, "nine is still allowed");
}

note("the pages");
{
    my $create = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/create.bml" or die $!; <$fh> };
    like($create, qr/Recovery->set_phrase\(\$acct->\{masterid\}\)/, "creation issues a phrase");
    like($create, qr/LJ::ehtml\(\$phrase\)/, "and shows it");
    my $rec = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/recovery.bml" or die $!; <$fh> };
    like($rec, qr/\$step_up_ok->\(\)/, "reissuing is behind the step-up");
    like($rec, qr/require_session/, "and a keyring session");
    my $sec = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/security.bml" or die $!; <$fh> };
    like($sec, qr/Recovery->has_phrase/, "the security page says whether one is set");
    unlike($sec, qr/generate|set_phrase/, "and never shows or makes one itself");
}

1;
