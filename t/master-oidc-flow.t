# -*-perl-*-
#
# The flow lifecycle around the crypto: a state is claimable exactly once (or
# CSRF via state stops working), identity maps on (provider, subject) and never
# on email, and linking refuses to point one identity at two keyrings.

use strict;
use Test::More 'no_plan';

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount.pm";
require "$ENV{LJHOME}/cgi-bin/LJ/MasterAccount/OIDC.pm";

package FakeDBH;
sub new { bless { flow=>{}, ident=>{} }, shift }
sub err { 0 }
sub do {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /INSERT INTO master_oidc_flow/) {
        my ($state)=@a[0]; $self->{flow}{$state}={ provider=>$a[1],nonce=>$a[2],
            verifier=>$a[3],bindhash=>$a[4],returnurl=>$a[5],timecreate=>$a[6] }; return 1;
    }
    if ($sql =~ /DELETE FROM master_oidc_flow/) {
        my ($state)=@a; my $k=$state; my $had=exists $self->{flow}{$k};
        delete $self->{flow}{$k}; return $had?1:0;
    }
    if ($sql =~ /INSERT INTO master_identity/) {
        my ($prov,$sub,$mid,$email)=@a; $self->{ident}{"$prov\0$sub"}=$mid; return 1;
    }
    if ($sql =~ /UPDATE master_identity SET timeused/) { return 1; }
    return 1;
}
sub selectrow_hashref {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /FROM master_oidc_flow/) { return $self->{flow}{$a[0]}; }
    return undef;
}
sub selectrow_array {
    my ($self,$sql,undef,@a)=@_;
    if ($sql =~ /FROM master_identity/) { return $self->{ident}{"$a[0]\0$a[1]"}; }
    return undef;
}
package main;

my $FAKE = FakeDBH->new;
my %MEMC;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled         = sub { 1 };
    *LJ::MasterAccount::memcache_prefix = sub { 'ma' };
    *LJ::get_dbh      = sub { $FAKE };
    *LJ::MemCache::get    = sub { $MEMC{$_[0]} };
    *LJ::MemCache::set    = sub { $MEMC{$_[0]}=$_[1]; 1 };
    *LJ::MemCache::delete = sub { delete $MEMC{$_[0]}; 1 };
}

note("a flow state is claimable exactly once");
{
    my $state='STATE123';
    $FAKE->do("INSERT INTO master_oidc_flow",undef,$state,'google','n','v','h','',time());
    my $r1 = LJ::MasterAccount::OIDC->claim_flow($state);
    ok($r1, "the first claim succeeds");
    is($r1->{provider}, 'google', "and returns the flow");
    ok(!LJ::MasterAccount::OIDC->claim_flow($state), "a second claim of the same state fails");
}

note("an expired flow is refused even if unreaped");
{
    my $state='OLD'; 
    $FAKE->do("INSERT INTO master_oidc_flow",undef,$state,'google','n','v','h','',
              time() - (($LJ::MASTER_OIDC_FLOW_TTL||600) + 60));
    ok(!LJ::MasterAccount::OIDC->claim_flow($state), "a stale row is not claimable");
}

note("a bogus state shape is rejected without touching the store");
{
    ok(!LJ::MasterAccount::OIDC->claim_flow('has spaces!'), "non-word state refused");
    ok(!LJ::MasterAccount::OIDC->claim_flow(undef), "undef refused");
}

note("identity maps on (provider, subject), never on email");
{
    ok(!LJ::MasterAccount::OIDC->identity_lookup('google','sub-A'), "unknown identity -> undef");
    ok(LJ::MasterAccount::OIDC->link_identity(masterid=>10, provider=>'google',
        subject=>'sub-A', email=>'a@example.com'), "link succeeds");
    is(LJ::MasterAccount::OIDC->identity_lookup('google','sub-A'), 10, "now resolves to the keyring");
    # a different subject with the SAME email does not resolve to that keyring
    ok(!LJ::MasterAccount::OIDC->identity_lookup('google','sub-B'),
       "a different subject is unknown even though it could share an email");
}

note("one identity cannot be linked to two keyrings");
{
    ok(LJ::MasterAccount::OIDC->link_identity(masterid=>10, provider=>'google', subject=>'sub-A'),
       "re-linking the same identity to the same keyring is a no-op success");
    ok(!LJ::MasterAccount::OIDC->link_identity(masterid=>99, provider=>'google', subject=>'sub-A'),
       "linking it to a different keyring is refused");
}

note("the binding cookie hard-fails on a duplicate, like every __Host- cookie here");
{
    my ($v,$e) = LJ::MasterAccount::OIDC->bindval_from_header('__Host-ijoidc=abc');
    is($v,'abc',"single value read");
    ($v,$e) = LJ::MasterAccount::OIDC->bindval_from_header('__Host-ijoidc=abc; __Host-ijoidc=xyz');
    is($v,undef,"two values -> none");
    is($e,'duplicate',"and flagged duplicate");
}

note("the outbound user-agent loads its own dependency");
{
    # OIDC.pm must load LWP itself: relying on a caller to have done so dies
    # the moment discovery runs outside a context that happened to have it.
    my $ua = eval { LJ::MasterAccount::OIDC::_ua() };
    ok($ua && $ua->can('get'), "_ua() builds a usable agent, not a load error");
}

note("with the feature off, nothing is attempted");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    ok(!LJ::MasterAccount::OIDC->claim_flow('STATE123'), "claim refuses");
    ok(!LJ::MasterAccount::OIDC->identity_lookup('google','sub-A'), "lookup refuses");
    is_deeply([LJ::MasterAccount::OIDC->providers], [], "no providers offered");
}
