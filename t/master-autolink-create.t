# -*-perl-*-
#
# Auto-link on creation. The load-bearing assertion here is the negative one:
# a journal created without a proof -- which is the overwhelming majority of
# account creations on this site, forever -- must reach no database, write no
# link, and emit no warning. "Absent" is the specification, not a degradation,
# so a noisy log line on that path would itself be the bug.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

our $REACHED_DB = 0;
our $CONSUMED   = 0;
our $LOGGED     = 0;
our @WARNINGS;

BEGIN { $SIG{__WARN__} = sub { push @WARNINGS, $_[0] } }

# Loaded by module name, not by file path. create_personal's hook uses
# `require LJ::MasterAccount::Proof`, and a file-path require lands under a
# different %INC key -- so the module would load a second time and silently
# replace the stubs below with the real subs.
use lib "$repo/cgi-bin";
require LJ::User;
require LJ::MasterAccount;
require LJ::MasterAccount::Proof;
require LJ::MasterAccount::Login;

{
    no warnings 'once', 'redefine';
    *LJ::get_dbh = sub { $REACHED_DB++; return undef };
    *LJ::MasterAccount::Proof::consume = sub { $CONSUMED++; return undef };
    *LJ::MasterAccount::Login::log_event = sub { $LOGGED++; return 1 };
}

local $LJ::DOMAIN          = "insanejournal.com";
local $LJ::MASTER_DOMAIN   = "auth.insanejournal.com";
local $LJ::MASTER_ACCOUNTS = 1;

my $personal  = bless { userid => 42, journaltype => 'P' }, 'LJ::User';
my $community = bless { userid => 43, journaltype => 'C' }, 'LJ::User';

my $reset = sub { $REACHED_DB = $CONSUMED = $LOGGED = 0; @WARNINGS = () };

note("the direct path: no proof, and therefore nothing at all");
{
    $reset->();
    LJ::User::_autolink_to_keyring($personal, undef);
    is($REACHED_DB, 0, "no database is reached");
    is($CONSUMED, 0, "no proof is consumed");
    is($LOGGED, 0, "no audit row is written");
    is(scalar(@WARNINGS), 0, "and nothing is warned on the site's commonest path");

    $reset->();
    LJ::User::_autolink_to_keyring($personal, "");
    is($REACHED_DB + $CONSUMED + $LOGGED, 0, "an empty handle is the same as none");
    is(scalar(@WARNINGS), 0, "still silent");
}

note("the flag and the kill switch both stop it before anything is read");
{
    $reset->();
    {
        local $LJ::MASTER_ACCOUNTS = 0;
        LJ::User::_autolink_to_keyring($personal, "somehandle");
    }
    is($CONSUMED, 0, "with keyrings off, no proof is consumed");
    is($REACHED_DB, 0, "and no database is reached");

    $reset->();
    {
        local $LJ::DISABLED{master_accounts} = 1;
        LJ::User::_autolink_to_keyring($personal, "somehandle");
    }
    is($CONSUMED, 0, "the kill switch stops it too");
    is($REACHED_DB, 0, "without reaching the database");
}

note("asylums cannot be linked, by construction");
{
    # Communities are managed by their maintainers, never by a keyring. The
    # guard is here as well as in the creation path so that no future caller
    # of create_community can reach it.
    $reset->();
    LJ::User::_autolink_to_keyring($community, "somehandle");
    is($CONSUMED, 0, "a community never consumes a proof");
    is($REACHED_DB, 0, "and never reaches the link table");
}

note("a proof that does not verify links nothing");
{
    # consume() is stubbed to fail, standing in for every reason it can:
    # wrong action, wrong targets, expired, already spent, or a
    # keyring session that has since been signed out.
    $reset->();
    my $ret = LJ::User::_autolink_to_keyring($personal, "somehandle");
    is($CONSUMED, 1, "the proof is offered for consumption");
    ok(!$ret, "and the link does not happen when it fails to burn");
    is($REACHED_DB, 0, "nothing is written");
    is($LOGGED, 0, "and nothing is logged");
}

note("the link is written only after the proof actually burns");
{
    $reset->();
    my @done;
    {
        no warnings 'once', 'redefine';
        local *LJ::MasterAccount::Proof::consume =
            sub { $CONSUMED++; return { masterid => 7, sessid => 9 } };
        local *LJ::get_dbh = sub {
            $REACHED_DB++;
            return bless {}, 'MockDBH';
        };
        local *LJ::MasterAccount::clear_links_cache = sub { push @done, 'links' };
        local *LJ::MasterAccount::clear_recovery_cache = sub { push @done, 'recovery' };
        LJ::User::_autolink_to_keyring($personal, "somehandle");
    }
    is($CONSUMED, 1, "the proof was consumed");
    is($MockDBH::LAST_SQL =~ /INSERT INTO master_link/ ? 1 : 0, 1,
       "a link row is inserted");
    like($MockDBH::LAST_SQL, qr/'A','C'/,
         "active and created-by-keyring, so it is usable immediately");
    is_deeply([sort @done], ['links', 'recovery'],
              "both caches are invalidated, or the switcher and recovery go stale");
    is($LOGGED, 1, "and the action is recorded in the audit log");
}

package MockDBH;
our $LAST_SQL = '';
sub do { my ($self, $sql) = @_; $LAST_SQL = $sql; return 1 }
sub err { return 0 }
