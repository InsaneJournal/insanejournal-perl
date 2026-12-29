# -*-perl-*-
#
# The byuser recovery key caches the row FACTS, not the verdict.
#
# Both clauses of the verdict are comparisons against the current time, so a
# cached verdict goes stale in the dangerous direction: "not blocked" computed
# while timelockout was still in the future would survive in cache for the
# whole TTL after timelockout passed, leaving a freshly linked journal
# recoverable by its old address for an hour. It is the one cache staleness
# here with a security consequence.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;

my $NOW = time();

note("the verdict is recomputed from facts, so crossing timelockout flips it");
{
    # one set of facts, read at two different moments
    my $facts = { link_status => 'A', masterid => 9,
                  timelockout => $NOW + 600, holduntil => undef };

    my $before = LJ::MasterAccount::_recovery_verdict($facts);
    is($before->{blocked}, 0, "before timelockout: recovery is open");

    # the same cached facts, now that the lockout instant has passed
    $facts->{timelockout} = $NOW - 1;
    my $after = LJ::MasterAccount::_recovery_verdict($facts);
    is($after->{blocked}, 1, "after timelockout: recovery is blocked");
    is($after->{reason}, 'linked', "and says why");
    is($after->{masterid}, 9, "naming the keyring to sign in to");
}

note("inside the window only the current address may reset");
{
    my $v = LJ::MasterAccount::_recovery_verdict(
        { link_status => 'A', masterid => 9, timelockout => $NOW + 600 });
    is($v->{blocked}, 0, "recovery is still open");
    is($v->{current_only}, 1, "but only to the current address");

    $v = LJ::MasterAccount::_recovery_verdict(
        { link_status => 'A', masterid => 9, timelockout => $NOW - 1 });
    ok(!$v->{current_only}, "once the window closes it is blocked outright instead");

    $v = LJ::MasterAccount::_recovery_verdict(
        { link_status => 'P', masterid => 9, timelockout => $NOW + 600 });
    ok(!$v->{current_only}, "a pending link restricts nothing");

    ok(!LJ::MasterAccount::_recovery_verdict({})->{current_only},
       "an unlinked journal resets by any address it always could");

    my $src = do { local $/; open my $fh, "<", "$repo/htdocs/lostinfo.bml"; <$fh> };
    like($src, qr/current_only.*?\$generic_sent->\(\)|\$generic_sent->\(\)\s*if \$recov->\{current_only\}/s,
         "lostinfo.bml refuses an older address with the generic response");
}

note("a pending link blocks nothing -- both sides have not agreed yet");
{
    my $v = LJ::MasterAccount::_recovery_verdict(
        { link_status => 'P', masterid => 9, timelockout => $NOW - 100 });
    is($v->{blocked}, 0, "status P does not block even past timelockout");
}

note("a hold blocks while it is live and stops when it lapses");
{
    my $live = LJ::MasterAccount::_recovery_verdict({ holduntil => $NOW + 60 });
    is($live->{blocked}, 1, "live hold blocks");
    is($live->{reason}, 'hold', "reason is the hold");

    my $lapsed = LJ::MasterAccount::_recovery_verdict({ holduntil => $NOW - 60 });
    is($lapsed->{blocked}, 0, "a lapsed hold does not block");
}

note("a hold outranks an un-elapsed link, and is compared the other way round");
{
    my $v = LJ::MasterAccount::_recovery_verdict(
        { link_status => 'A', masterid => 3, timelockout => $NOW + 600,
          holduntil => $NOW + 60 });
    is($v->{blocked}, 1, "hold blocks even though the link window is open");
    is($v->{reason}, 'hold', "the hold is the reason given");
}

note("no link and no hold is not blocked");
{
    is(LJ::MasterAccount::_recovery_verdict({})->{blocked}, 0, "empty facts");
}

note("what the cache holds is facts, not a verdict");
{
    # a verdict hash has 'blocked'; a facts hash has the raw columns. If this
    # ever inverts, the verdict is being cached again.
    my $src = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount.pm"; <$fh> };
    my ($fn) = $src =~ /sub recovery_state_for_user \{(.*?)\n\}/s;
    ok($fn, "found recovery_state_for_user");
    like($fn, qr/MemCache::set\(\s*\$memkey,\s*\$facts/,
         "the hash written to cache is the facts hash");
    unlike($fn, qr/MemCache::set\(\s*\$memkey,\s*\$state/,
           "a verdict is never written to cache");
}
