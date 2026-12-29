# -*-perl-*-
#
# The keyring lives on its own subdomain, which means the session code sees a
# host shaped exactly like a journal subdomain. Treated as one, domain_cookie
# would return "ljdomsess.auth", a cookie nothing ever sets, get_remote() on
# that origin would be permanently undef, and the switcher could never say
# which journal you were signed in as -- reporting "not signed in to a
# journal" to someone who plainly was.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";
require "$repo/cgi-bin/LJ/Session.pm";

local $LJ::DOMAIN        = "insanejournal.com";
local $LJ::DOMAIN_WEB    = "www.insanejournal.com";
local $LJ::USER_DOMAIN   = "insanejournal.com";
local $LJ::MASTER_DOMAIN = "auth.insanejournal.com";
local %LJ::SUBDOMAIN_FUNCTION = ('users' => 'journal', 'asylums' => 'journal');

note("the keyring origin is not a journal");
{
    my $url = "https://auth.insanejournal.com/keyring/index.bml";
    is(LJ::Session->domain_journal($url), undef,
       "no journal is derived from the keyring host");
    is(LJ::Session->domain_cookie($url), undef,
       "so no per-domain cookie is looked for, and the master cookie is used");
}

note("the hosts that were already right stay right");
{
    is(LJ::Session->domain_cookie("https://www.insanejournal.com/"), undef,
       "www still uses the master cookie");
    is(LJ::Session->domain_cookie("https://insanejournal.com/"), undef,
       "the bare domain still uses the master cookie");
    is(LJ::Session->domain_cookie("https://alice.insanejournal.com/"), "ljdomsess.alice",
       "a journal subdomain still gets its own domain cookie");
    is(LJ::Session->domain_cookie("https://users.insanejournal.com/bob/"), "ljdomsess.users.bob",
       "and so does a shared journal subdomain");
}

note("only the exact keyring host is excused");
{
    # A prefix or suffix match here would hand an attacker-registrable
    # lookalike the master cookie path instead of its own domain cookie.
    is(LJ::Session->domain_cookie("https://evilauth.insanejournal.com/"), "ljdomsess.evilauth",
       "a lookalike prefix is still treated as a journal");
    is(LJ::Session->domain_cookie("https://AUTH.InsaneJournal.com/"), undef,
       "the host comparison is case-insensitive");
}

note("with the keyring host unset, nothing changes");
{
    local $LJ::MASTER_DOMAIN = undef;
    is(LJ::Session->domain_cookie("https://auth.insanejournal.com/"), "ljdomsess.auth",
       "the exemption is not applied when no keyring host is configured");
}
