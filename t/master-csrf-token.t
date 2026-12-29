# -*-perl-*-
#
# Keyring CSRF tokens bind to the KEYRING session, not the journal one.
#
# The site's own LJ::form_auth binds to the journal session id, which changes
# on every switch -- so a token minted in one strip tab dies the moment another
# tab switches, which is the multi-tab case a keyring exists to serve.
#
# The expiry is the part most likely to be got wrong, and it is checked hard
# here: the primitive this is modelled on performs NO age check, because its
# $stime names the secret by the hour rather than the mint time, and nothing in
# this tree reaps the secrets table. A token that merely copied that pattern
# would be target-bound, session-bound, and effectively permanent.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::MasterAccount;

my $SECRET = 'a' x 32;
{
    no warnings 'once','redefine';
    *LJ::MasterAccount::enabled = sub { 1 };
    *LJ::get_secret = sub {
        my $t = $_[0];
        unless ($t) { $t = time(); $t -= $t % 3600; }
        return wantarray ? ($t, $SECRET) : $SECRET;
    };
}

my $SESS  = { masterid => 7, sessid => 1234 };
my $OTHER = { masterid => 7, sessid => 9999 };   # same keyring, other browser
my $URI   = '/keyring/switch.bml';

sub mint {
    my %a = @_;
    return LJ::MasterAccount->form_auth(
        session => ($a{session} || $SESS), uri => $URI,
        target => $a{target});
}
sub check {
    my %a = @_;
    return LJ::MasterAccount->check_form_auth(
        session => ($a{session} || $SESS), uri => ($a{uri} || $URI),
        target => $a{target}, token => $a{token});
}
# build a token with an arbitrary mint time, to drive the age check directly
sub mint_at {
    my ($mtime, $sess, $target) = @_;
    my $stime = time(); $stime -= $stime % 3600;
    my $sig = LJ::MasterAccount::_master_token_sig(
        $stime, $mtime, $SECRET, $sess || $SESS, $URI,
        defined $target ? $target : '');
    return "mtok1:$stime:$mtime:$sig";
}

note("a token round-trips for the session and target it was minted for");
{
    my $t = mint(target => 55);
    ok($t, "a token was minted");
    like($t, qr/\Amtok1:\d+:\d+:[0-9a-f]+\z/, "expected shape");
    ok(check(token => $t, target => 55), "verifies");
}

note("it is bound to the keyring session, which is the whole point");
{
    my $t = mint(target => 55);
    ok(!check(token => $t, target => 55, session => $OTHER),
       "a token from another browser on the SAME keyring is refused");
    ok(!check(token => $t, target => 55,
              session => { masterid => 8, sessid => 1234 }),
       "a token for another keyring is refused");
}

note("it is bound to the target and the URI");
{
    my $t = mint(target => 55);
    ok(!check(token => $t, target => 56), "replaying for another journal is refused");
    ok(!check(token => $t, target => 55, uri => '/keyring/logout.bml'),
       "replaying at another endpoint is refused");
    ok(check(token => $t, target => 55), "but the original pairing still verifies");
}

note("expiry is enforced here, because the primitive enforces none");
{
    my $ttl = $LJ::MASTER_TOKEN_TTL || 1800;
    ok(check(token => mint_at(time() - 60), target => undef), "a minute old: fine");
    ok(check(token => mint_at(time() - ($ttl - 30))), "just inside the window: fine");
    ok(!check(token => mint_at(time() - ($ttl + 30))), "just outside: refused");
    ok(!check(token => mint_at(time() + 600)),
       "a mint time in the future is refused, not treated as fresh");
}

note("a token minted 59 minutes into the hour gets its full life");
{
    # This is the case the separate mint-time field exists for. $stime is the
    # top of the hour, so a naive age check against $stime would call this
    # token 59 minutes old the instant it was made and refuse it outright --
    # killing roughly the back half of every hour.
    my $t = mint_at(time());
    my $stime = (split /:/, $t)[1];
    my $into  = time() - $stime;
    ok(check(token => $t), "valid regardless of how far into the hour it was minted")
        or diag("minted $into s into the hour");
}

note("malformed and tampered tokens are refused");
{
    ok(!check(token => undef), "undef");
    ok(!check(token => ''), "empty");
    ok(!check(token => 'garbage'), "not a token");
    ok(!check(token => 'ajax2:' . time() . ':0:deadbeef'), "wrong version prefix");
    my $t = mint();
    (my $bad = $t) =~ s/[0-9a-f]\z/x/;
    ok(!check(token => $bad), "a flipped signature byte");
    my ($v,$st,$mt,$sig) = split /:/, $t, 4;
    ok(!check(token => "$v:$st:" . ($mt - 3600) . ":$sig"),
       "moving the mint time invalidates it -- it is inside the HMAC");
}

note("off means off");
{
    no warnings 'once','redefine';
    local *LJ::MasterAccount::enabled = sub { 0 };
    is(LJ::MasterAccount->form_auth(session => $SESS), '', "mints nothing");
    ok(!check(token => mint_at(time())), "and verifies nothing");
}

note("every form that mints a token names where it posts");
{
    # The token binds the destination URI. Minting it against the page being
    # rendered instead of the form's action would silently refuse every
    # submission: the switcher is rendered on /strip and posts to
    # /keyring/switch.bml. Each half is correct on its own, so only a check of
    # the two together catches it.
    my @bad;
    foreach my $f (glob("$repo/htdocs/keyring/*.bml")) {
        my $src = do { local $/; open my $fh, "<", $f or die $!; <$fh> };
        # look at each mint call plus the two lines after it
        while ($src =~ /form_auth\(session[^;]{0,200};/gs) {
            my $call = $&;
            push @bad, (split m{/}, $f)[-1] unless $call =~ /uri\s*=>/;
        }
    }
    is_deeply([sort @bad], [], "no mint call relies on the current request's uri")
        or diag("missing a destination uri: @bad");
}

note("every form that posts to a keyring endpoint carries the keyring token");
{
    # The other way to get this wrong: a form on the keyring origin that
    # carries the site's own token (LJ::form_auth, keyed on the journal
    # session) to an endpoint that checks the keyring's. The endpoint sees no
    # master_auth at all and answers "expired", which reads as a transient
    # fault rather than a missing field. Every form whose action is one of
    # the endpoints that check the keyring token must mint one, for that
    # endpoint.
    my %checks;   # endpoint file -> 1 where it calls check_form_auth
    foreach my $f (glob("$repo/htdocs/keyring/*.bml")) {
        my $src = do { local $/; open my $fh, "<", $f or die $!; <$fh> };
        $checks{ (split m{/}, $f)[-1] } = 1 if $src =~ /MasterAccount->check_form_auth\(/;
    }
    ok($checks{'proof.bml'} && $checks{'switch.bml'}, "the proof and switch endpoints check the keyring token");

    my @bad;
    foreach my $f (glob("$repo/htdocs/keyring/*.bml")) {
        my $src = do { local $/; open my $fh, "<", $f or die $!; <$fh> };
        my $name = (split m{/}, $f)[-1];
        while ($src =~ /<form method='post' action='(?:\$LJ::MASTER_SITEROOT\/keyring\/)?(\w+\.bml)'[^>]*>(.{0,600}?)<\/form>/gs) {
            my ($to, $inner) = ($1, $2);
            next unless $checks{$to};
            push @bad, "$name -> $to"
                unless $inner =~ /master_auth/ && $inner =~ /uri => '\/keyring\/\Q$to\E'/
                    || $src =~ /form_auth\(session => \$sess,\s*uri => '\/keyring\/\Q$to\E'\)/;
        }
    }
    is_deeply(\@bad, [], "each such form mints a keyring token for the endpoint it posts to")
        or diag("wrong or missing token: @bad");
}

note("a token minted for one endpoint does not work at another");
{
    # the everyday shape: minted while rendering /strip, submitted to
    # /keyring/switch.bml -- the two must agree by binding, not by luck
    my $t = LJ::MasterAccount->form_auth(session => $SESS, uri => '/strip');
    ok(!LJ::MasterAccount->check_form_auth(
           session => $SESS, uri => '/keyring/switch.bml', token => $t),
       "minted on /strip, refused at /keyring/switch.bml");

    my $right = LJ::MasterAccount->form_auth(
        session => $SESS, uri => '/keyring/switch.bml');
    ok(LJ::MasterAccount->check_form_auth(
           session => $SESS, uri => '/keyring/switch.bml', token => $right),
       "minted for the destination, accepted there");
}

note("a mint with no destination refuses rather than binding the wrong one");
{
    is(LJ::MasterAccount->form_auth(session => $SESS), '',
       "no uri means no token, instead of a token that cannot work");
}

note("a target bound at mint must be supplied at check");
{
    # The same mistake on the target binding. The pin form binds which journal
    # is being pinned; an endpoint that checked without that binding would
    # compare against the empty string and refuse every pin. It would look like
    # nothing happening rather than like a failure, because that endpoint
    # redirects whether it succeeds or not.
    my $t = LJ::MasterAccount->form_auth(
        session => $SESS, uri => $URI, target => 55);

    ok(!LJ::MasterAccount->check_form_auth(
           session => $SESS, uri => $URI, token => $t),
       "checked with no target at all: refused");
    ok(LJ::MasterAccount->check_form_auth(
           session => $SESS, uri => $URI, target => 55, token => $t),
       "checked with the target it was minted for: accepted");

    # and the reverse, so neither side can be quietly dropped
    my $u = LJ::MasterAccount->form_auth(session => $SESS, uri => $URI);
    ok(!LJ::MasterAccount->check_form_auth(
           session => $SESS, uri => $URI, target => 55, token => $u),
       "minted without a target, checked with one: refused");
}

