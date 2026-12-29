# -*-perl-*-
#
# The master surface is reachable on its own origin and nowhere else. The
# "nowhere else" half is the load-bearing one: LJ::URI routes __rpc_ paths
# under any vhost, so a master endpoint that answered on a journal subdomain
# would sit same-origin with that journal owner's own JavaScript.

use strict;
use Test::More 'no_plan';
use File::Basename ();

# LJ::MasterAccount deliberately depends on nothing but $LJ:: globals, so this
# runs without ljlib.pl and its memcached/DBI chain. That is a property worth
# keeping: routing and the kill switch are exactly the things you want to be
# able to check quickly.
my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
require "$repo/cgi-bin/LJ/MasterAccount.pm";

local $LJ::DOMAIN        = "insanejournal.com";
local $LJ::MASTER_DOMAIN = "auth.insanejournal.com";
local %LJ::MASTER_URI_MAP = (
    '/strip'         => 'keyring/strip.bml',
    '/switcher_data' => 'keyring/switcher_data.bml',
    '/hotlist_edit'  => 'keyring/hotlist_edit.bml',
    '/switch.bml'    => 'keyring/switch.bml',
);

note("host matching");
{
    ok( LJ::MasterAccount->is_master_host("auth.insanejournal.com"), "the master origin");
    ok( LJ::MasterAccount->is_master_host("AUTH.InsaneJournal.COM"), "Host is case-insensitive");
    ok( LJ::MasterAccount->is_master_host("auth.insanejournal.com:443"), "port is ignored");
    ok(!LJ::MasterAccount->is_master_host("www.insanejournal.com"), "www is not the master origin");
    ok(!LJ::MasterAccount->is_master_host("alice.insanejournal.com"), "a journal is not");

    # An unanchored match would accept an attacker-registrable lookalike.
    ok(!LJ::MasterAccount->is_master_host("evilauth.insanejournal.com"), "no prefix match");
    ok(!LJ::MasterAccount->is_master_host("auth.insanejournal.com.evil.test"), "no suffix match");
    ok(!LJ::MasterAccount->is_master_host(undef), "undef Host is not the master origin");
}

note("path mapping");
{
    is( LJ::MasterAccount->uri_file("/strip"), "keyring/strip.bml", "allowlisted path");
    is( LJ::MasterAccount->uri_file("/switch.bml"), "keyring/switch.bml", "switch endpoint");
    is( LJ::MasterAccount->uri_file("/keyring/login.bml"), "keyring/login.bml", "/keyring/*.bml by pattern");
    is( LJ::MasterAccount->uri_file("/keyring/journalpassword.bml"), "keyring/journalpassword.bml", "long page name");
    is( LJ::MasterAccount->uri_file("/login.bml"), undef, "the site's own login is untouched");
    is( LJ::MasterAccount->uri_file("/master/login.bml"), undef, "the old /master/ prefix is not served");
    is( LJ::MasterAccount->uri_file("/keyring/"), "keyring/index.bml", "the bare directory serves the dashboard");
    is( LJ::MasterAccount->uri_file("/keyring"), undef, "but not without the trailing slash");
    is( LJ::MasterAccount->uri_file("/nope"), undef, "unknown path");
    is( LJ::MasterAccount->uri_file(undef), undef, "undef path");
}

note("the path pattern cannot be walked out of htdocs/keyring/");
{
    is( LJ::MasterAccount->uri_file("/keyring/../../etc/passwd"), undef, "parent traversal");
    is( LJ::MasterAccount->uri_file("/keyring/sub/dir.bml"), undef, "nested path");
    is( LJ::MasterAccount->uri_file("/keyring/login.bml/x"), undef, "trailing segment");
    is( LJ::MasterAccount->uri_file("/keyring/login.pl"), undef, "non-bml extension");
    is( LJ::MasterAccount->uri_file("/keyring/.bml"), undef, "empty filename");
}

note("beta and production share one keyspace, and the switch gates it");
{
    # There is deliberately no per-site prefix: a keyring is the same keyring
    # from either site, so its cache entries must be too.
    local $LJ::MASTER_ACCOUNTS = 1;
    local $LJ::DOMAIN = "insanejournal.com";
    is( LJ::MasterAccount->memcache_prefix, 'ma', "the prefix on production");
    local $LJ::DOMAIN = "insanejournal.biz";
    is( LJ::MasterAccount->memcache_prefix, 'ma', "is the same prefix on beta");

    local $LJ::MASTER_ACCOUNTS = 0;
    is( LJ::MasterAccount->memcache_prefix, undef,
        "and with the feature off there is no prefix, so cache-first paths refuse too");
}

note("the feature is inert unless switched on");
{
    local $LJ::DOMAIN = "insanejournal.com";

    local $LJ::MASTER_ACCOUNTS = 0;
    ok(!LJ::MasterAccount->enabled, "off by default");

    local $LJ::MASTER_ACCOUNTS = 1;
    ok( LJ::MasterAccount->enabled, "on when configured");

    # A dev box or the legacy .org zone runs the same keyring as anywhere
    # else; nothing about the domain switches the feature off.
    local $LJ::DOMAIN = "example.test";
    ok( LJ::MasterAccount->enabled, "and the domain has no say in it");
}

1;

note("every mapped path has a page behind it");
{
    # A map entry pointing at a file that was never written breaks nothing
    # until something links to it, so nothing notices.
    #
    # Read from ljdefaults.pl, NOT from the fixture map above: the fixture is
    # this test's own copy, so checking it would only prove the fixture agrees
    # with itself while the real map carried a dangling entry.
    my $src = do {
        local $/;
        open my $fh, "<", "$repo/cgi-bin/ljdefaults.pl" or die $!;
        <$fh>;
    };
    # the declaration closes with ") unless %LJ::MASTER_URI_MAP;", not ");"
    my ($block) = $src =~ /%LJ::MASTER_URI_MAP\s*=\s*\((.*?)\n\)/s;
    ok($block, "found the real URI map in ljdefaults.pl");

    my @pairs = $block =~ /'([^']+)'\s*=>\s*'([^']+)'/g;
    ok(@pairs, "and it has entries");

    my @missing;
    while (my ($uri, $target) = splice(@pairs, 0, 2)) {
        push @missing, "$uri -> $target" unless -f "$repo/htdocs/$target";
    }
    is_deeply([sort @missing], [], "no mapped path points at a missing file")
        or diag("dangling: @missing");
}
