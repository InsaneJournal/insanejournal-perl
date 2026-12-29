# -*-perl-*-
#
# Journals on custom domains get a link to the switcher instead of the frame.
#
# A page on alice.example is a different site from the keyring origin, so a
# frame there never receives the keyring cookie and would sit empty for
# everyone. The link opens a full-page switcher on the keyring origin by
# top-level navigation, which does carry the cookie. What this pins:
#
#   the frame everywhere it can work, the link only where it cannot;
#   the link the same for every signed-in reader, keyring or not, so a page's
#   own scripts cannot learn from the markup who holds one;
#   switching from there lands on the same page at the journal's own
#   subdomain, which the return check already allows -- no new destination.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }

our ($HOST, $URI, %NOTES, $REMOTE, %USERS, $KEYRING_LOOKUPS, $COOKIE);
{
    no warnings 'once', 'redefine';
    *LJ::eurl  = sub { my $s = shift; $s =~ s/([^\w\-.])/sprintf("%%%02X", ord($1))/ge; $s };
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g;
                       $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; $s =~ s/'/&#39;/g; $s };
    *LJ::ejs   = sub { my $a = shift; $a =~ s/[\"\'\\]/\\$&/g; $a =~ s/\r?\n/\\n/gs; $a };
    *LJ::get_remote = sub { $REMOTE };
    *LJ::load_user  = sub { $USERS{ $_[0] } };
    *LJ::journal_base = sub { my ($u, $v) = @_; die "not the subdomain form" unless $v eq 'users';
                              (my $h = $u->{user}) =~ s/_/-/g; "https://$h.insanejournal.com" };
    package FakeNotes; sub get { $main::NOTES{ $_[1] } }
    package FakeReq;   sub new { bless {}, shift }
                       sub headers_in { { Host => $main::HOST, Cookie => $main::COOKIE } }
                       sub notes { bless {}, 'FakeNotes' }
                       sub uri { $main::URI }
    package main;
    *Apache2::RequestUtil::request = sub { FakeReq->new };
}
# By module name, and everything up front: a module that later says
# "use LJ::MasterAccount" would otherwise load it a second time and put the
# real subs back over the mocks below.
use lib "$repo/cgi-bin";
require LJ::MasterAccount;
require LJ::MasterAccount::Switch;
{
    no warnings 'redefine';
    *LJ::MasterAccount::nav_label = sub { 'Keyring' };
    # anything that would tell whether THIS reader has a keyring
    *LJ::MasterAccount::Session::current = sub { $KEYRING_LOOKUPS++; () };
    *LJ::MasterAccount::linked_users     = sub { $KEYRING_LOOKUPS++; [] };
    *LJ::MasterAccount::switcher_entries = sub { $KEYRING_LOOKUPS++; [] };
}
$LJ::DOMAIN = "insanejournal.com";
$LJ::USER_DOMAIN = "insanejournal.com";
$LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";
$LJ::MASTER_ACCOUNTS = 1;
%USERS = ( alice => { user => 'alice', journaltype => 'P' },
           my_comm => { user => 'my_comm', journaltype => 'C' } );
my $M = 'LJ::MasterAccount';

sub page { my %o = @_; $HOST = $o{host}; $URI = $o{uri} // '/'; %NOTES = %{ $o{notes} || {} };
           $COOKIE = exists $o{cookie} ? $o{cookie} : 'ijkeyring=1';
           $REMOTE = exists $o{remote} ? $o{remote} : { user => 'reader' }; $KEYRING_LOOKUPS = 0 }

note("which pages are custom domains");
{
    for my $h (qw(insanejournal.com www.insanejournal.com alice.insanejournal.com
                  asylums.insanejournal.com auth.insanejournal.com ALICE.InsaneJournal.com:443)) {
        page(host => $h);
        ok(!$M->on_custom_domain, "$h is the site itself");
    }
    for my $h (qw(alice.example example.org www.alicejournal.net insanejournal.com.evil.test)) {
        page(host => $h);
        ok($M->on_custom_domain, "$h is a custom domain");
    }
}

note("the frame where it works, the link where it cannot");
{
    page(host => 'alice.insanejournal.com', uri => '/12.html');
    my $html = $M->strip_frame_html("https://alice.insanejournal.com/12.html");
    like($html, qr/<iframe/, "a journal subdomain gets the frame");
    unlike($html, qr/kr-launch/, "and not the link");

    page(host => 'alice.insanejournal.com', uri => '/12.html', cookie => 'ljuniq=abc');
    is($M->strip_frame_html("https://alice.insanejournal.com/12.html"), '',
       "but only for a browser holding a keyring");
    is($M->strip_frame_fallback_html("https://alice.insanejournal.com/12.html"), '',
       "on the fallback path too");

    page(host => 'alice.example', uri => '/12.html', notes => { kr_vhost_journal => 'alice' });
    $html = $M->strip_frame_html("https://alice.example/12.html");
    unlike($html, qr/<iframe/, "a custom domain never gets the frame -- it could only sit empty");
    like($html, qr/id='kr-launch'/, "it gets the link");
    like($html, qr{href='https://auth\.insanejournal\.com/keyring/switcher\.bml\?ret=}, "to the full-page switcher");
    like($html, qr/target='_top'/, "as a top-level navigation, which is what carries the keyring cookie");
}

note("signed-in readers see it, and all of them see the same thing");
{
    page(host => 'alice.example', notes => { kr_vhost_journal => 'alice' }, remote => undef);
    is($M->strip_frame_html('x'), '', "a signed-out reader sees nothing at all");

    page(host => 'alice.example', uri => '/12.html', notes => { kr_vhost_journal => 'alice' },
         remote => { user => 'has_keyring' });
    my $a = $M->strip_frame_html('x');
    page(host => 'alice.example', uri => '/12.html', notes => { kr_vhost_journal => 'alice' },
         remote => { user => 'no_keyring' });
    my $b = $M->strip_frame_html('x');
    is($a, $b, "identical markup for any two signed-in readers");
    is($KEYRING_LOOKUPS, 0, "and nothing about the reader's keyring was even looked up");
}

note("switching from there comes back to the same page on the journal's own subdomain");
{
    page(host => 'alice.example', uri => '/2024/05/', notes => { kr_vhost_journal => 'alice' });
    is($M->launcher_return, "https://alice.insanejournal.com/2024/05/", "same path, canonical host");
    is(LJ::MasterAccount::Switch->validate_return($M->launcher_return),
       "https://alice.insanejournal.com/2024/05/", "which the switch's existing return check accepts as it stands");
    is(LJ::MasterAccount::Switch->validate_return("https://alice.example/2024/05/"),
       "$LJ::MASTER_SITEROOT/keyring/index.bml", "while the custom domain itself is still refused");

    page(host => 'comm.example', uri => '/1.html', notes => { kr_vhost_journal => 'my_comm' });
    ok(!$M->launcher_return, "a community's paths differ between hosts, so it gets no return");
    like($M->strip_frame_html('x'), qr{switcher\.bml'}, "and its link carries none -- the switch lands on the keyring page");

    page(host => 'alice.example', uri => '/1.html', notes => {});
    ok(!$M->launcher_return, "nor does a page whose journal the request never recorded");
}

note("the fallback path places the link, not the frame, and only once");
{
    page(host => 'alice.example', uri => '/1.html', notes => { kr_vhost_journal => 'alice' });
    my $fb = $M->strip_frame_fallback_html('x');
    unlike($fb, qr/<iframe|createElement\("iframe"\)/, "no frame");
    like($fb, qr/getElementById\('kr-launch'\)/, "skips itself if the ordinary path already ran");
    unlike($fb, qr{</a>|</div>}, "and no closing tag appears raw inside its script");
    is(scalar(() = $fb =~ /<script/g), 1, "one script");

    page(host => 'alice.example', notes => { kr_vhost_journal => 'alice' }, remote => undef);
    is($M->strip_frame_fallback_html('x'), '', "and nothing for a signed-out reader");
}

note("with keyrings off, nothing anywhere");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    page(host => 'alice.example', notes => { kr_vhost_journal => 'alice' });
    is($M->strip_frame_html('x'), '', "no link");
    is($M->strip_frame_fallback_html('x'), '', "no fallback");
}

note("the full-page switcher and the routing note");
{
    my $page = do { local $/; open my $fh, "<", "$repo/htdocs/keyring/switcher.bml" or die $!; <$fh> };
    like($page, qr/require_session/, "the switcher needs a keyring session");
    like($page, qr/validate_return\(\$GET\{ret\}\)/, "and checks the return before it goes into the form");
    like($page, qr/action='\$LJ::MASTER_SITEROOT\/keyring\/switch\.bml'/, "posting to the ordinary switch");
    like($page, qr/form_auth\(session => \$sess,\s*uri => '\/keyring\/switch\.bml'\)/, "with the token it expects");
    my $trans = do { local $/; open my $fh, "<", "$repo/cgi-bin/Apache/LiveJournal.pm" or die $!; <$fh> };
    like($trans, qr/return 404 unless \$user;\s*\n(?:\s*#.*\n)*\s*\$r->notes->set\('kr_vhost_journal', \$user\);/,
         "the custom-domain route records which journal it is serving");
}

1;
