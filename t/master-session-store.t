# -*-perl-*-
#
# The database half of the master session layer. Guarded on IS_DEV_SERVER
# because masteracct is shared between beta and production the same way journal
# data is -- a test that writes here on a non-dev box writes real rows.
#
# The pure parsing half is in t/master-session-cookie.t and needs no database.

use strict;
use Test::More;
use lib "$ENV{LJHOME}/cgi-bin";
require 'ljlib.pl';
use LJ::MasterAccount;
use LJ::MasterAccount::Session;

plan skip_all => "not a dev server; masteracct is shared with production"
    unless $LJ::IS_DEV_SERVER;
plan skip_all => "no masteracct role configured"
    unless $LJ::DBINFO{masteracct};
plan 'no_plan';

my $dbh = LJ::get_dbh("masteracct");
ok($dbh, "masteracct role connects") or BAIL_OUT("no handle");
is($dbh->selectrow_array("SELECT DATABASE()"), 'masteracct',
   "connected to masteracct, not the global database");

# far outside any real id, so cleanup cannot reach a live row
my $MID = 999999;
$dbh->do("DELETE FROM master_session WHERE masterid=?", undef, $MID);

note("create and round trip");
my $sess = LJ::MasterAccount::Session->create($MID, exptype => 'short');
ok($sess && $sess->{sessid}, "create returns a session");
is(length($sess->{auth}), 20, "auth is the full width");
cmp_ok($sess->{timeexpire}, '>', time(), "expiry in the future");

my $cookie = LJ::MasterAccount::Session->cookie_string(
    $sess->{masterid}, $sess->{sessid}, $sess->{auth});
my $loaded = LJ::MasterAccount::Session->from_cookie_value($cookie);
ok($loaded, "the cookie loads back");
is($loaded->{sessid}, $sess->{sessid}, "same session");

note("every mismatch refuses");
ok(!LJ::MasterAccount::Session->from_cookie_value(
     LJ::MasterAccount::Session->cookie_string($MID, $sess->{sessid}, 'x' x 20)),
   "wrong auth");
# a session that does not agree with its own cookie about whose it is has no
# business authenticating anyone, so this refuses rather than trusting the row
ok(!LJ::MasterAccount::Session->from_cookie_value(
     LJ::MasterAccount::Session->cookie_string($MID + 1, $sess->{sessid}, $sess->{auth})),
   "masterid disagreeing with the row");
ok(!LJ::MasterAccount::Session->from_cookie_value("v1:m$MID:s99999999:a" . ('a' x 20)),
   "unknown sessid");

note("expiry is enforced from the row, not the cookie");
$dbh->do("UPDATE master_session SET timeexpire=? WHERE sessid=?",
         undef, time() - 1, $sess->{sessid});
LJ::MemCache::delete([ $MID, LJ::MasterAccount->memcache_prefix .
                             ":sess:$MID:$sess->{sessid}" ]);
ok(!LJ::MasterAccount::Session->from_cookie_value($cookie), "an expired session refuses");
$dbh->do("DELETE FROM master_session WHERE masterid=?", undef, $MID);

note("sign out everywhere");
my $keep = LJ::MasterAccount::Session->create($MID, exptype => 'short');
my $drop = LJ::MasterAccount::Session->create($MID, exptype => 'long');
my $keep_cookie = LJ::MasterAccount::Session->cookie_string(
    $keep->{masterid}, $keep->{sessid}, $keep->{auth});
my $drop_cookie = LJ::MasterAccount::Session->cookie_string(
    $drop->{masterid}, $drop->{sessid}, $drop->{auth});

is(LJ::MasterAccount::Session->destroy_all($MID, except => $keep->{sessid}), 1,
   "destroy_all sweeps the others");
ok(LJ::MasterAccount::Session->from_cookie_value($keep_cookie), "the spared one survives");
# the cache entry has to go too, or a destroyed session keeps authenticating
# until it would have expired -- which is the whole case this exists for
ok(!LJ::MasterAccount::Session->from_cookie_value($drop_cookie),
   "the swept one is gone from cache as well as the database");

ok(LJ::MasterAccount::Session->destroy($MID, $keep->{sessid}), "destroy reports success");
ok(!LJ::MasterAccount::Session->from_cookie_value($keep_cookie), "and it no longer loads");

is($dbh->selectrow_array("SELECT COUNT(*) FROM master_session WHERE masterid=?",
                         undef, $MID), 0, "nothing left behind");

$dbh->do("DELETE FROM master_session WHERE masterid=?", undef, $MID);
1;
