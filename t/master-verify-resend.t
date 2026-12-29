# -*-perl-*-
#
# Sending a keyring's address confirmation again. The first one can go missing,
# and without a way to ask again the keyring can never add a journal. It is
# capped because each send mails an address nobody has proven yet. And a
# keyring whose address a provider vouched for was never sent one, so its
# creation page must not say that one is on the way.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Login;

sub slurp { my $f = shift; local $/; open my $fh, "<", "$repo/$f" or die "$f: $!"; return <$fh>; }

our ($ENABLED, $STATUS, $SENT_TODAY, $DBERR, $SENDS) = (1, 'N', 0, 0, 0);
{
    package FakeDBH;
    sub new { bless {}, shift }
    sub selectrow_array { return $main::SENT_TODAY }
    sub err { $main::DBERR }
}
{
    no warnings 'once', 'redefine';
    *LJ::MasterAccount::enabled = sub { $ENABLED };
    *LJ::MasterAccount::load    = sub { { masterid => 7, email => 'k@example.com', email_status => $STATUS } };
    *LJ::get_dbh                = sub { FakeDBH->new };
    *LJ::MasterAccount::Login::send_verification = sub { $SENDS++; 1 };
}
my $L = 'LJ::MasterAccount::Login';

note("the rules");
{
    local ($SENDS, $SENT_TODAY) = (0, 1);
    is_deeply([ $L->resend_verification(7) ], [ 1 ], "an unconfirmed keyring can ask again");
    is($SENDS, 1, "and one mail goes out");
}
{
    local ($SENDS, $STATUS) = (0, 'A');
    is_deeply([ $L->resend_verification(7) ], [ 0, 'confirmed' ], "a confirmed one has nothing to confirm");
    is($SENDS, 0, "and nothing is sent");
}
{
    local $LJ::MASTER_VERIFY_SEND_MAX_PER_DAY = 5;
    local ($SENDS, $SENT_TODAY) = (0, 4);
    is(($L->resend_verification(7))[0], 1, "the fifth mail of the day is allowed");
    local $SENT_TODAY = 5;
    is_deeply([ $L->resend_verification(7) ], [ 0, 'ratelimit' ], "the sixth is not");
    is($SENDS, 1, "so only the allowed one was sent");
}
{
    local ($SENDS, $DBERR) = (0, 1);
    is_deeply([ $L->resend_verification(7) ], [ 0, 'failed' ], "a failed count is not taken as zero");
    is($SENDS, 0, "and sends nothing");
}
{
    local ($SENDS, $ENABLED) = (0, 0);
    is(($L->resend_verification(7))[0], 0, "switched off: refused");
    is($SENDS, 0, "and nothing sent");
}

note("the keyring page offers it only where it applies");
{
    my $page = slurp("htdocs/keyring/index.bml");
    my ($post) = $page =~ /(if \(LJ::did_post\(\) && \(\$POST\{action\} \|\| ''\) eq 'resend_verify'\) \{.*?\n    \})/s;
    ok($post, "found the handler");
    my $check = index($post // '', 'check_form_auth(');
    my $send  = index($post // '', 'resend_verification(');
    ok($check >= 0 && $send > $check, "the keyring's form token is checked before anything is sent");
    like($post // '', qr/target => 'resend_verify'/, "a token for this form, not another");
    like($post // '', qr/BML::redirect\(/, "and it goes back to a GET, so a reload does not send again");
    my ($warn) = $page =~ /(if \(\$acct->\{email_status\} ne 'A'\) \{.*?\n    \})/s;
    like($warn // '', qr/action => 'resend_verify'/, "the button sits inside the not-confirmed warning");
    my $text = slurp("htdocs/keyring/index.bml.text");
    like($text, qr/^\.verify\.$_=\S/m, "a string for .verify.$_") for qw(notarrived btn sent ratelimit failed);
}

note("the creation page does not promise a mail that was never sent");
{
    my $page = slurp("htdocs/keyring/create.bml");
    like($page, qr/my \$conf = \$vouched \? '\.confirmed' : '';/, "a vouched address gets its own wording");
    like($page, qr/BML::ml\("\.done\.text\$conf"/, "for the confirmation line");
    like($page, qr/BML::ml\("\.done\.next\$conf"/, "and for what to do next");
    my $text = slurp("htdocs/keyring/create.bml.text");
    like($text, qr/^\.done\.text\.confirmed=.*already confirmed/m, "which says it is already confirmed");
    unlike(($text =~ /^\.done\.text\.confirmed=(.*)$/m)[0] // '', qr/sent/i, "and does not say anything was sent");
}
