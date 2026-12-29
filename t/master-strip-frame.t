# -*-perl-*-
#
# The frame injected into journal pages can break in ways a syntax check
# cannot see: a qq{} quote that ends at the first brace of the listener emits
# the rest of the function as text, and a heredoc terminator with trailing
# characters stops terminating and duplicates the whole block. Both compile
# cleanly. So this asserts on the rendered string, not on the file parsing.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

{
    no warnings 'once', 'redefine';
    *LJ::eurl = sub { my $s = shift; $s =~ s/([^\w\-.])/sprintf("%%%02X", ord($1))/ge; $s };
    *LJ::ehtml = sub { my $s = shift; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g;
                       $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; $s };
}
require "$repo/cgi-bin/LJ/MasterAccount.pm";
# By name, so strip_wanted's own require finds it loaded and keeps the mock.
unshift @INC, "$repo/cgi-bin";
require LJ::MasterAccount::Session;

our $HINT = 1;
{
    no warnings 'redefine';
    *LJ::MasterAccount::Session::hint_present = sub { $HINT };
}

local $LJ::DOMAIN = "insanejournal.com";
local $LJ::MASTER_SITEROOT = "https://auth.insanejournal.com";

note("only a browser holding a keyring gets the frame");
{
    # An invisible auth. frame that may submit forms and navigate the page, on
    # every journal page, got journals flagged by Google Safe Browsing as
    # social engineering. Visitors without a keyring -- and crawlers -- must
    # get none of it.
    local $LJ::MASTER_ACCOUNTS = 1;
    local $HINT = 0;
    is(LJ::MasterAccount->strip_frame_html("https://x.insanejournal.com/1.html"), '',
       "no frame without the keyring hint");
    is(LJ::MasterAccount->strip_frame_fallback_html("https://x.insanejournal.com/1.html"), '',
       "and no fallback script that would create one");
}

note("setting the hint");
{
    # It has to reach every journal subdomain, so the domain is the site's,
    # spelled as one string -- the config's cookie domain can be an arrayref.
    my @set;
    no warnings 'redefine', 'once';
    local *LJ::Session::set_cookie = sub { push @set, [@_] };
    package FakeHintReq { sub new { bless {}, shift } sub pnotes { my $s = shift;
        return $s->{$_[0]} if @_ == 1; $s->{$_[0]} = $_[1] } }
    my $req = FakeHintReq->new;
    local *Apache2::RequestUtil::request = sub { $req };
    local $LJ::MASTER_ACCOUNTS = 1;
    local $LJ::COOKIE_DOMAIN = ["", ".insanejournal.com"];

    LJ::MasterAccount::Session->set_hint_cookie({ exptype => 'long', timeexpire => 2_000_000_000 });
    is(scalar @set, 1, "one header");
    my %o = @{ $set[0] }[2 .. $#{ $set[0] }];
    is($set[0][0], 'ijkeyring', "named ijkeyring");
    is($set[0][1], '1', "valued 1");
    is($o{domain}, '.insanejournal.com', "for the whole site, as a plain string");
    ok($o{http_only} && $o{secure}, "HttpOnly and Secure");
    is($o{expires}, 2_000_000_000, "expiring with a long session");

    LJ::MasterAccount::Session->set_hint_cookie({ exptype => 'long', timeexpire => 2_000_000_000 });
    is(scalar @set, 1, "not repeated within a request");

    LJ::MasterAccount::Session->clear_hint_cookie;
    is(scalar @set, 2, "clearing sends one more");
    my %c = @{ $set[1] }[2 .. $#{ $set[1] }];
    ok($c{delete}, "as a delete");
    is($c{domain}, '.insanejournal.com', "on the same domain, or it would not match");
}

note("reading the hint");
{
    my $S = 'LJ::MasterAccount::Session';
    ok($S->hint_in_header("ijkeyring=1"), "alone");
    ok($S->hint_in_header("ljuniq=abc; ijkeyring=1; ljsession=x"), "among others");
    ok(!$S->hint_in_header("ijkeyring=0"), "only the value it sets counts");
    ok(!$S->hint_in_header("xijkeyring=1; ijkeyring1=1"), "not a cookie whose name merely contains it");
    ok(!$S->hint_in_header("__Host-ijmaster=v1:m1:s1:a" . ("a" x 20)), "the keyring cookie itself is not the hint");
    ok(!$S->hint_in_header(""), "no cookies");
    ok(!$S->hint_in_header(undef), "no header");
}

note("the switch still wins");
{
    local $LJ::MASTER_ACCOUNTS = 0;
    is(LJ::MasterAccount->strip_frame_html("https://x.insanejournal.com/1.html"), '',
       "nothing at all is emitted with master accounts off");
}

local $LJ::MASTER_ACCOUNTS = 1;
my $html = LJ::MasterAccount->strip_frame_html("https://x.insanejournal.com/1.html");

note("the markup is well formed");
is(scalar(() = $html =~ /<iframe/g), 1, "exactly one iframe");
is(scalar(() = $html =~ /id="kr-frame"/g), 1, "exactly one element claiming the id");
is(scalar(() = $html =~ /<script/g), 1, "exactly one script");
is(scalar(() = $html =~ /<\/script>/g), 1, "the script is closed exactly once");

note("no part of the Perl source leaked into the page");
unlike($html, qr/KRFRAME/, "the heredoc terminator does not appear in the output");
unlike($html, qr/\bqq\{/, "no literal qq{ from a quote that ended early");
unlike($html, qr/\bsub\s+\w+\s*\{/, "no function definition text");
unlike($html, qr/\$\w+/, "every interpolation actually interpolated");

note("the listener is complete and guarded");
like($html, qr/addEventListener\("message"/, "it listens for the height message");
like($html, qr{\Qe.origin !== "https://auth.insanejournal.com"\E},
     "and refuses a message from any other origin");
is(scalar(() = $html =~ /\{/g), scalar(() = $html =~ /\}/g),
   "braces balance, so the listener body is whole");

note("the return URL survives into the frame src");
like($html, qr{\?ret=https%3A%2F%2Fx\.insanejournal\.com%2F1\.html},
     "ret is escaped, not dropped or double-decoded");

note("making room: what the strip would cover is moved, once, and measured");
{
    # Journal styles pin navigation and the restyled control strip with
    # position:fixed or absolute in the top few pixels. Body padding moves
    # none of those, so without this the strip covers them.
    like($html, qr/if \(window\.krStripListener\) return;/, "registered once, however many paths emit it");
    like($html, qr/position !== "fixed" && c\.position !== "absolute"/, "it looks at fixed and absolute elements");
    like($html, qr/function contained\(el, fixed\)/, "but not ones that move with a container");
    like($html, qr/closest\("\.kr-noshift"\)/, "and a style can opt an element out");
    like($html, qr/Math\.abs\(m\.post - m\.at\) > 0\.5\) continue/,
         "whatever followed the page's own content when the padding grew is left alone");
    like($html, qr/getBoundingClientRect\(\)\.top - k\.post\) > 0\.5\) continue/,
         "as is anything a moved parent already carried, or it would move twice");
    like($html, qr/m\.fixed && m\.at > window\.innerHeight \/ 2\) continue/,
         "fixed elements in the bottom half (footers) stay put");
    like($html, qr/setProperty\("margin-top"/, "moved with margin-top, so the style's own top and transform still apply");
    unlike($html, qr/style\.(top|transform) = \(/, "never by rewriting top or transform");
    like($html, qr/m\.fixed \? vis : applied/, "fixed ones by how much strip is showing, the rest by its height");
    like($html, qr/addEventListener\("scroll", onmove/, "and fixed ones follow the strip as it scrolls away");
    like($html, qr/--kr-strip-height/, "the height is published for styles that want exact control");
    unlike($html, qr/lj_controlstrip/, "the control strip is not special-cased; it is moved like anything else");
}

note("the fallback frame gets the same listener");
{
    # A layout that never prints the control strip gets the frame from a script
    # in <head>. That frame used to arrive with no listener, so it never grew
    # and the switcher never appeared on those journals.
    my $fb = LJ::MasterAccount->strip_frame_fallback_html("https://x.insanejournal.com/1.html");
    like($fb, qr{\Qe.origin !== "https://auth.insanejournal.com"\E}, "it listens, for the keyring origin only");
    like($fb, qr/if \(window\.krStripListener\) return;/, "and only once if the page also prints the frame");
    is(scalar(() = $fb =~ /<script/g), 1, "in one script");
    unlike($fb, qr/\$\w+/, "every interpolation actually interpolated");
    is(scalar(() = $fb =~ /\{/g), scalar(() = $fb =~ /\}/g), "braces balance");
}

note("the frame call sits in body content, never inside the <body> tag");
{
    # Two schemes open <body ...> across two lines. An insertion that assumes
    # a single-line tag lands in the middle of background="...", where the
    # iframe's first quote closes the attribute and garbles the tag. Neither
    # scheme is user-selectable, so nothing visibly breaks -- which is exactly
    # why it needs a test rather than an eye.
    #
    # The check: between the <body that precedes the call and the call itself,
    # there must be a '>' that closes the tag. BML constructs are stripped
    # first, because <?imgprefix?> contains a '>' that is not a tag close and
    # would satisfy the check by accident.
    my @looks = glob("$repo/cgi-bin/bml/scheme/*.look");
    ok(scalar @looks, "found scheme files");

    my @bad;
    foreach my $f (@looks) {
        my $src = do { local $/; open my $fh, "<", $f or die $!; <$fh> };
        my $at = index($src, 'strip_frame_html');
        next if $at < 0;
        # cut at the opening of the BML tag, not at the function name: the call
        # itself contains "MasterAccount->", whose '>' would otherwise satisfy
        # the check and make this guard pass against the very thing it is for.
        my $callat = rindex($src, '<?', $at);
        next if $callat < 0;
        my $before = substr($src, 0, $callat);
        my $bodyat = rindex(lc $before, '<body');
        next if $bodyat < 0;
        my $between = substr($before, $bodyat);
        $between =~ s/<\?.*?\?>//gs;      # BML tags carry their own '>'
        push @bad, (split m{/}, $f)[-1] unless $between =~ />/;
    }
    is_deeply(\@bad, [], "no scheme injects the frame inside its <body> tag")
        or diag("garbled: @bad");
}

note("every S1 view sets the frame before any path that renders the page");
{
    # An S1 view can render its page from more than one place -- the friends
    # view has a separate early return for a journal with no friends -- and
    # a frame assigned after one of those returns is a frame that page never
    # gets. So for each view the assignment must precede EVERY fill of its
    # _PAGE template, not merely the last one.
    my $src = do { local $/; open my $fh, "<", "$repo/cgi-bin/ljviews.pl" or die $!; <$fh> };
    for my $view (qw(lastn friends calendar day)) {
        my ($body) = $src =~ /\nsub create_view_$view\b(.*?)\n}\n/s;
        ok($body, "found create_view_$view");
        my $tmpl = uc($view) . "_PAGE";
        my $assign = index($body, "_page{'control_strip'} =");
        ok($assign >= 0, "$view assigns the frame");
        my @fills;
        my $pos = 0;
        while (($pos = index($body, "fill_var_props(\$vars, '$tmpl'", $pos)) >= 0) {
            push @fills, $pos; $pos++;
        }
        ok(scalar @fills, "$view renders $tmpl somewhere");
        my @unguarded = grep { $_ < $assign } @fills;
        is(scalar @unguarded, 0, "$view: every $tmpl render comes after the frame is set")
            or diag("$view fills $tmpl at @unguarded, frame set at $assign");
    }
}
