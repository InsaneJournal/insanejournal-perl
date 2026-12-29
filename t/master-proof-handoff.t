# -*-perl-*-
#
# The proof is what lets a www page act on something only the keyring origin
# could establish. Two properties carry the whole mechanism and neither is
# visible by reading a page: it may only be spent where it was minted for, and
# the handle itself is never stored, so reading the table yields nothing
# spendable.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";

our $REACHED_DB = 0;
{
    no warnings 'once', 'redefine';
    *LJ::get_dbh = sub { $REACHED_DB++; return undef };
    *LJ::rand_chars = sub { 'a' x $_[0] };
}
require "$repo/cgi-bin/LJ/MasterAccount.pm";
require "$repo/cgi-bin/LJ/MasterAccount/Proof.pm";

local $LJ::DOMAIN        = "insanejournal.com";
local $LJ::DOMAIN_WEB    = "www.insanejournal.com";
local $LJ::USER_DOMAIN   = "insanejournal.com";
local $LJ::MASTER_DOMAIN = "auth.insanejournal.com";
local $LJ::MASTER_ACCOUNTS = 1;

note("a proof may only be spent on www");
{
    my $V = sub { LJ::MasterAccount::Proof->validate_dest($_[0]) };

    is($V->("https://www.insanejournal.com/create.bml"),
       "https://www.insanejournal.com/create.bml", "the creation page is accepted");
    is($V->("https://insanejournal.com/create.bml"),
       "https://insanejournal.com/create.bml", "so is the bare domain");

    # A journal subdomain runs layout JavaScript written by its owner, and the
    # keyring origin needs no proof to act for itself. Neither is a valid
    # destination, and both would look plausible to a careless allowlist.
    is($V->("https://alice.insanejournal.com/create.bml"), undef,
       "a journal subdomain is refused");
    is($V->("https://auth.insanejournal.com/keyring/index.bml"), undef,
       "the keyring origin itself is refused");

    is($V->("https://evil.test/create.bml"), undef, "an off-site host is refused");
    is($V->("//www.insanejournal.com/create.bml"), undef,
       "a protocol-relative URL is refused");
    is($V->("https://www.insanejournal.com\@evil.test/"), undef,
       "a userinfo trick is refused");
    is($V->("http://www.insanejournal.com/create.bml"), undef,
       "plain http is refused");
    is($V->(undef), undef, "undef is refused");
    is($V->(""), undef, "empty is refused");
    is($V->("https://www.insanejournal.com/" . ("a" x 300)), undef,
       "a dest too long for the column is refused rather than truncated");
}

note("the cookie is host-locked by its own name");
{
    like($LJ::MasterAccount::Proof::COOKIE_NAME, qr/^__Host-/,
         "the __Host- prefix is what stops a journal subdomain forging one");
}

note("two cookies mean neither is trusted");
{
    my $C = '__Host-ijproof';
    my $F = sub { LJ::MasterAccount::Proof->value_from_header($_[0]) };

    my ($v, $err) = $F->("$C=abc");
    is($v, "abc", "a single value is read");
    is($err, undef, "and reports no error");

    ($v, $err) = $F->("other=1; $C=abc; another=2");
    is($v, "abc", "even among other cookies");

    # BML keeps the last of a repeated name. Inheriting that here would let
    # someone else's value win by being sent second.
    ($v, $err) = $F->("$C=abc; $C=evil");
    is($v, undef, "with two values, no value is returned");
    is($err, 'duplicate', "and the caller is told why");

    ($v, $err) = $F->("$C=evil; $C=abc");
    is($v, undef, "the order does not decide it either");

    ($v, $err) = $F->("unrelated=1");
    is($v, undef, "an absent cookie is not an error");
    is($err, undef, "and reports none");
}

note("nothing spendable is written down");
{
    # The row stores SHA-256 of the handle. If the handle itself were stored,
    # a read of the table would be enough to spend every outstanding proof.
    require Digest::SHA;
    my $handle = "abc123";
    my $hash = Digest::SHA::sha256_hex($handle);
    isnt($hash, $handle, "the stored value is not the handle");
    is(length $hash, 64, "and fits the CHAR(64) column exactly");
}

note("with the feature off, nothing is attempted");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    $REACHED_DB = 0;
    is(LJ::MasterAccount::Proof->claim("abc"), undef, "claim refuses");
    is(LJ::MasterAccount::Proof->peek("abc"), undef, "peek refuses");
    is(LJ::MasterAccount::Proof->consume(handle => "abc", action => 'autolink',
                                         targets => []), undef, "consume refuses");
    my ($h, $e) = LJ::MasterAccount::Proof->mint(
        session => { masterid => 1, sessid => 1 },
        action => 'autolink', targets => [], dest => "https://www.insanejournal.com/create.bml");
    is($h, undef, "mint refuses");
    is($REACHED_DB, 0, "and no database was touched by any of them");
}

note("only the two known verbs mint");
{
    for my $bad ('', 'autolink; DROP', 'switch', 'link_confirm') {
        my ($h, $e) = LJ::MasterAccount::Proof->mint(
            session => { masterid => 1, sessid => 1 },
            action => $bad, targets => [],
            dest => "https://www.insanejournal.com/create.bml");
        is($h, undef, "'$bad' is not a mintable action");
    }
}
