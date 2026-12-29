# -*-perl-*-
#
# What support may do to a keyring: unlink a journal, and delete a keyring
# that holds nothing. Never take one over, re-point a link, or change a
# journal's password. Unlink is the operation that re-arms a journal's email
# recovery, so a talked-into mass unlink is a bulk takeover through the safe
# tool -- hence a daily cap per agent, and a second agent once one keyring has
# lost several journals to support in a month.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Link;
require LJ::MasterAccount::Login;
require LJ::MasterAccount::Support;

my $MID = 5;
my ($AGENT, $AGENT2) = (500, 501);

package FakeU;
sub new { my ($c, $id, %o) = @_; bless { userid => $id, %o }, $c }
sub userid { $_[0]{userid} }
sub user { "j" . $_[0]{userid} }
sub email_raw { "j" . $_[0]{userid} . '@example.test' }

package FakeDBH;
sub new {
    my ($c, %o) = @_;
    bless { links => $o{links} || {}, agent_today => $o{agent_today} || 0,
            master_month => $o{master_month} || 0, queue => {}, nextq => 10,
            acct => $o{acct}, sql => [] }, $c;
}
sub err { 0 }
sub selectrow_hashref {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /FROM master_link WHERE userid=\?/) {
        my $l = $s->{links}{$a[0]} or return undef;
        return { masterid => $l->{masterid}, status => 'A', timelockout => 0 };
    }
    if ($sql =~ /FROM master_support_queue WHERE qid=\?/) { my $q = $s->{queue}{$a[0]}; return $q ? { %$q } : undef }
    return undef;
}
sub selectrow_array {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    return $s->{agent_today}  if $sql =~ /actorid=\? AND actortype='P' AND action='unlink'/;
    return $s->{master_month} if $sql =~ /masterid=\? AND actortype='P' AND action='unlink'/;
    if ($sql =~ /COUNT\(\*\) FROM master_link WHERE masterid=\? AND status='A'/) {
        return scalar grep { $_->{masterid} == $a[0] } values %{ $s->{links} };
    }
    return undef;
}
sub selectall_arrayref { my ($s) = @_; return [ map { { %$_ } } sort { $a->{qid} <=> $b->{qid} } values %{ $s->{queue} } ] }
sub do {
    my ($s, $sql, undef, @a) = @_;
    push @{ $s->{sql} }, $sql;
    if ($sql =~ /^INSERT INTO master_support_queue/) {
        my $qid = $s->{nextq}++;
        my @c = qw(masterid userid action requested_by note timecreate);
        $s->{queue}{$qid} = { qid => $qid, map { $c[$_] => $a[$_] } 0 .. $#c };
        $s->{mysql_insertid} = $qid;
        return 1;
    }
    if ($sql =~ /^DELETE FROM master_support_queue WHERE qid=\?/) { return delete $s->{queue}{$a[0]} ? 1 : 0 }
    return 1;
}
package main;

our ($FAKE, @LOGGED, @UNLINKED, @MAIL, @DELETED, %ACCT, @LINKED_USERS);
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::MasterAccount::_db     = sub { $FAKE };
    *LJ::MasterAccount::load    = sub { $ACCT{$_[1]} };
    *LJ::MasterAccount::linked_users = sub { [ @LINKED_USERS ] };
    *LJ::MasterAccount::delete_account = sub { my (undef, $mid, %a) = @_; push @DELETED, [ $mid, \%a ]; (1, {}) };
    *LJ::MasterAccount::Login::log_event = sub { my (undef, %e) = @_; push @LOGGED, \%e; 1 };
    *LJ::MasterAccount::Link::unlink_journal = sub {
        my (undef, %a) = @_; push @UNLINKED, \%a;
        delete $FAKE->{links}{ $a{u}->userid }; (1) };
    *LJ::MasterAccount::Support::_mail = sub { my (undef, $to, $ev, $v) = @_; push @MAIL, [ $to, $ev, { %$v } ] };
    *LJ::load_userid = sub { FakeU->new($_[0]) };
}
$LJ::MASTER_SUPPORT_UNLINK_MAX_PER_DAY = 20;
$LJ::MASTER_SUPPORT_UNLINK_K = 3;
my $S = 'LJ::MasterAccount::Support';
my $agent  = FakeU->new($AGENT);
my $agent2 = FakeU->new($AGENT2);

sub reset_world {
    my %o = @_;
    $FAKE = FakeDBH->new(links => { 90 => { masterid => $MID }, 91 => { masterid => $MID } }, %o);
    %ACCT = ($MID => { masterid => $MID, email => 'owner@example.test', status => 'A' });
    @LINKED_USERS = (FakeU->new(90), FakeU->new(91));
    @LOGGED = @UNLINKED = @MAIL = @DELETED = ();
}

note("an ordinary support unlink: the support route, the agent as actor, and everyone told");
{
    reset_world();
    my ($ok, $what) = $S->unlink(agent => $agent, u => FakeU->new(90), note => 'ticket 123');
    ok($ok, "done") or diag($what); is($what, 'done', "outright");
    is(scalar @UNLINKED, 1, "one unlink");
    is($UNLINKED[0]{route}, 'support', "by the support route");
    is($UNLINKED[0]{support}, 1, "marked as support");
    is($UNLINKED[0]{actorid}, $AGENT, "with the agent as actor");
    my ($log) = grep { $_->{action} eq 'support_unlink' } @LOGGED;
    ok($log, "logged as a support unlink");
    is($log->{actortype}, 'P', "by a person"); is($log->{actorid}, $AGENT, "this agent");
    like($log->{detail}, qr/ticket 123/, "with the ticket");
    is_deeply([ map { $_->[0] } @MAIL ], [ 'owner@example.test' ], "the keyring is told, and nobody else");
    is($MAIL[0][1], 'support_unlink', "with the support notice");
    is($MAIL[0][2]{user}, 'j90', "naming the journal");
}

note("one person, one mail: a keyring at the journal's own address is not told twice");
{
    reset_world();
    $ACCT{$MID}{email} = 'J90@Example.test';
    my ($ok) = $S->unlink(agent => $agent, u => FakeU->new(90));
    ok($ok, "done");
    is(scalar @MAIL, 0, "no separate keyring mail: the journal's own notice reaches the same mailbox");
}

note("the journal's notice goes to its current address only, on the support route");
{
    my $link = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $link =~ /\nsub unlink_journal \{(.*?)\n\}/s;
    like($fn, qr/send_notice\(\$masterid, \$u, 'unlink', \{\},\s*current_only => \(\$route eq 'support' \? 1 : 0\)\)/,
         "narrowed exactly when support did it");
}

note("refusals: not linked, and the agent's daily cap");
{
    reset_world();
    my ($ok, $why) = $S->unlink(agent => $agent, u => FakeU->new(77));
    ok(!$ok, "a journal on no keyring"); is($why, 'notlinked', "is not linked");
    reset_world(agent_today => 20);
    ($ok, $why) = $S->unlink(agent => $agent, u => FakeU->new(90));
    ok(!$ok, "twenty today"); is($why, 'agentcap', "is the cap");
    is(scalar @UNLINKED, 0, "and nothing was done");
    reset_world(agent_today => 19);
    ($ok) = $S->unlink(agent => $agent, u => FakeU->new(90));
    ok($ok, "nineteen is not");
}

note("the second agent: past the threshold the request waits, and the requester cannot approve it");
{
    reset_world(master_month => 3);
    my ($ok, $what, $qid) = $S->unlink(agent => $agent, u => FakeU->new(90), note => 'ticket 9');
    ok($ok && $what eq 'queued', "queued rather than done") or diag("$ok $what");
    ok($qid, "with an id");
    is(scalar @UNLINKED, 0, "nothing unlinked yet");
    is(scalar @MAIL, 0, "nobody told yet");
    my ($log) = grep { $_->{action} eq 'support_queue' } @LOGGED;
    ok($log, "the queueing is logged"); is($log->{actorid}, $AGENT, "to the requester");
    is(scalar @{ $S->queue }, 1, "it is in the queue");

    my ($no, $why) = $S->approve(agent => $agent, qid => $qid);
    ok(!$no, "the same agent"); is($why, 'sameagent', "cannot approve it");
    is(scalar @{ $S->queue }, 1, "and it is still there");

    @LOGGED = ();
    ($ok, $what) = $S->approve(agent => $agent2, qid => $qid, note => 'agreed');
    ok($ok, "a different agent can") or diag($what); is($what, 'done', "and it is done");
    is(scalar @UNLINKED, 1, "one unlink");
    is($UNLINKED[0]{actorid}, $AGENT2, "attributed to the approver");
    my ($done) = grep { $_->{action} eq 'support_unlink' } @LOGGED;
    like($done->{detail}, qr/approved q=$qid/, "recorded as an approval");
    is(scalar @{ $S->queue }, 0, "the queue is empty");

    ($no, $why) = $S->approve(agent => $agent2, qid => $qid);
    ok(!$no, "approving again"); is($why, 'noqueue', "finds nothing");
}

note("the approver is still under their own daily cap");
{
    reset_world(master_month => 3);
    my (undef, undef, $qid) = $S->unlink(agent => $agent, u => FakeU->new(90));
    $FAKE->{agent_today} = 20;
    my ($ok, $why) = $S->approve(agent => $agent2, qid => $qid);
    ok(!$ok, "refused"); is($why, 'agentcap', "by the cap");
}

note("discarding");
{
    reset_world(master_month => 5);
    my (undef, undef, $qid) = $S->unlink(agent => $agent, u => FakeU->new(90));
    ok($S->discard(agent => $agent2, qid => $qid), "discarded");
    is(scalar @{ $S->queue }, 0, "gone");
    is(scalar @UNLINKED, 0, "with nothing done");
}

note("deleting a keyring: only an empty one");
{
    reset_world();
    my ($ok, $why, %e) = $S->delete_keyring(agent => $agent, masterid => $MID, note => 't1');
    ok(!$ok, "a keyring holding journals"); is($why, 'haslinks', "is refused"); is($e{count}, 2, "saying how many");
    is(scalar @DELETED, 0, "and untouched");

    $FAKE->{links} = {};
    ($ok, $why) = $S->delete_keyring(agent => $agent, masterid => $MID, note => 't1');
    ok($ok, "an empty one is deleted") or diag($why);
    is($DELETED[0][0], $MID, "that one");
    is($DELETED[0][1]{support}, 1, "as support"); is($DELETED[0][1]{actorid}, $AGENT, "by this agent");
    my ($log) = grep { $_->{action} eq 'support_delete' } @LOGGED;
    ok($log, "logged"); is($log->{actortype}, 'P', "as a person");
    is_deeply([ @{ $MAIL[0] }[0, 1] ], [ 'owner@example.test', 'support_delete' ], "the address is told");

    ($ok, $why) = $S->delete_keyring(agent => $agent, masterid => 404);
    ok(!$ok, "no such keyring"); is($why, 'nomaster', "is nothing");
}

note("the unlink route in Link.pm names the agent, and the tool is gated");
{
    my $link = do { local $/; open my $fh, "<", "$repo/cgi-bin/LJ/MasterAccount/Link.pm" or die $!; <$fh> };
    my ($fn) = $link =~ /\nsub unlink_journal \{(.*?)\n\}/s;
    like($fn, qr/\$route eq 'support'/, "there is a support route");
    like($fn, qr/return \(0, 'noactor'\) unless \$args\{support\} && \$args\{actorid\}/, "and it needs an actor");
    my $page = do { local $/; open my $fh, "<", "$repo/htdocs/admin/keyring.bml" or die $!; <$fh> };
    like($page, qr/check_priv\(\$remote, 'keyring'\)/, "the page needs the keyring priv");
    like($page, qr/LJ::check_form_auth\(\)/, "and a form token");
    unlike($page, qr/journalpassword|set_password|JournalPassword/, "and cannot change a journal's password");
    # from a journal, never the keyring's other journals
    my ($journal_block) = $page =~ /# --- a journal -+\n(.*?)# --- a keyring/s;
    unlike($journal_block, qr/linked_users/, "a journal lookup never lists the keyring's journals");
    my ($keyring_block) = $page =~ /# --- a keyring -+\n(.*?)# --- the queue/s;
    like($keyring_block, qr/if \(\$verified\) \{.*?linked_users/s, "a keyring lists its journals only after the phrase is checked");
}

1;
