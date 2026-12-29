# -*-perl-*-
#
# When a page's code block fails, what reaches the visitor and what reaches
# the error log.  The die text names server file paths and the host that ran
# it, so visitors must get a generic message while the log keeps everything.
#
# The real BML block runner and the real codeerror hook from lj-bml-init.pl
# are driven here against a fake request, so the code block is compiled and
# run the way a page's is.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }
use lib "$repo/cgi-bin";

require "$repo/cgi-bin/Apache/BML.pm";
require "$repo/cgi-bin/LJ/Error.pm";
require "$repo/cgi-bin/ljtextutil.pl";

package FakeRequest;
sub new      { my ($class, %f) = @_; return bless { status => 200, %f }, $class }
sub method   { $_[0]{method} }
sub hostname { $_[0]{hostname} }
sub uri      { $_[0]{uri} }
sub status   { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }

# mod_perl 2's args: with an argument it REPLACES the query string and returns
# the old one, so $r->args("name") is true for any request that had a query
# string.
sub args {
    my $self = shift;
    my $old = $self->{args};
    $self->{args} = shift if @_;
    return $old;
}

# A deliberate, visitor-facing error of the kind the code throws on purpose.
package LJ::Error::Test::TooBig;
our @ISA = ('LJ::Error');
sub user_caused { 1 }
sub as_html     { "That picture is too big." }

package LJ::Error::Test::BrokenRenderer;
our @ISA = ('LJ::Error');
sub user_caused { 1 }
sub as_html     { die "renderer exploded\n" }

package main;

our ($PRIV, @WARNINGS);
{
    no warnings 'once', 'redefine';
    *Apache2::RequestUtil::request = sub { $Apache::BML::r };
    *LJ::errobj     = \&LJ::Error::errobj;
    *LJ::isdb       = sub { 0 };    # no case here dies with a DB handle
    *LJ::get_remote = sub { return { user => 'someone' } };
    *LJ::check_priv = sub {
        my ($u, $priv, $arg) = @_;
        return $PRIV && $u && $priv eq 'siteadmin' && $arg eq 'serverview';
    };
}
$SIG{__WARN__} = sub { push @WARNINGS, $_[0] };

# The hook file starts by loading the site config; nothing in it matters to
# the codeerror hook, so the test doesn't depend on a local one existing.
$INC{"$repo/cgi-bin/ljconfig.pl"} = 1;
my $env = do {
    local $Apache::BML::conf_pl = {};
    my $file = "$repo/cgi-bin/lj-bml-init.pl";
    do $file or die "loading $file: " . ($@ || $!);
    $Apache::BML::conf_pl;
};
ok($env->{'HOOK-codeerror'}, "lj-bml-init.pl registers a codeerror hook");

$LJ::SERVER_NAME = 'ip-10-0-4-12.us-east-2.compute.internal';
my $PAGE = '/home/lj/htdocs/go.bml';

my $n = 0;
sub run_block {
    my ($code, %opt) = @_;
    my $req = fields::new('BML::Request');
    $req->{env}        = exists $opt{env} ? $opt{env} : $env;
    $req->{file}       = $PAGE;
    $req->{BlockStack} = [];
    $req->{blockref}   = {};
    $req->{blockflags} = {};
    $req->{scratch}    = {};

    # Code blocks are cached by their text; keep each case's compile its own.
    $n++;
    $code = "# case $n\n$code";

    my %get = %{ $opt{get} || {} };
    local $Apache::BML::r = FakeRequest->new(
        method => 'GET', hostname => 'www.insanejournal.com', uri => '/go.bml',
        args => join('&', map { "$_=$get{$_}" } sort keys %get));
    local %BMLCodeBlock::GET = %get;
    local $LJ::IS_DEV_SERVER = $opt{dev};
    local $PRIV = $opt{priv};
    @WARNINGS = ();

    my $out = Apache::BML::bml_block($req, '_CODE', $code, { DO_CODE => 1 });
    return ($out, $Apache::BML::r->status, join('', @WARNINGS));
}

sub log_ref {
    my $log = shift;
    my ($ref) = $log =~ /BML code error \[([0-9a-f]+)\]/;
    return $ref;
}

my $CRASH = 'my $dbr; return $dbr->selectrow_array("SELECT 1");';
my $UNDEF_METHOD = qr/Can't call method "selectrow_array" on an undefined value/;

# A crash seen by an anonymous visitor: the case seen on prod.
{
    my ($out, $status, $log) = run_block($CRASH);
    unlike($out, qr{/home/lj}, "crash: no server path in the page");
    unlike($out, qr/ip-10-0|compute\.internal/, "crash: no hostname in the page");
    unlike($out, qr/selectrow_array|undefined value/, "crash: no die text in the page");
    like($out, qr/something went wrong/, "crash: visitor gets the generic message");
    is($status, 500, "crash: page answers 500, not 200");

    like($log, $UNDEF_METHOD, "crash: log keeps the die text");
    like($log, qr{at /home/lj/htdocs/go\.bml line \d+}, "crash: log keeps the page and line");
    like($log, qr/\@ ip-10-0-4-12\.us-east-2\.compute\.internal/, "crash: log keeps the server name");
    like($log, qr{GET www\.insanejournal\.com/go\.bml}, "crash: log says which request");
    my $ref = log_ref($log);
    ok($ref, "crash: log line carries a reference");
    like($out, qr/reference \Q$ref\E\b/, "crash: the page quotes the same reference") if $ref;
}

# The prod leak: any request with a query string showed the raw die, because
# the old hook's check for show_raw_error wrote the query string instead of
# reading it.
{
    my ($out, $status) = run_block($CRASH,
        get => { journal => 'onewaytickets', itemid => 758136, dir => 'next' });
    unlike($out, qr{/home/lj|ip-10-0|selectrow_array}, "query string: still nothing internal in the page");
    is($status, 500, "query string: still 500");
}

# An ordinary die, not just the undefined-method kind.
{
    my ($out, $status, $log) = run_block('die "Unable to send password reset email.";');
    unlike($out, qr/password reset|\/home\/lj/, "plain die: message and path stay out of the page");
    like($out, qr/something went wrong/, "plain die: generic message");
    like($log, qr/Unable to send password reset email\. at \/home\/lj\/htdocs\/go\.bml/, "plain die: logged in full");
}

# A die with an object rather than a string.
{
    my ($out, $status, $log) = run_block('die { secret => "/home/lj/etc" };');
    unlike($out, qr/HASH\(|\/home\/lj/, "object die: nothing internal in the page");
    is($status, 500, "object die: 500");
    like($log, qr/BML code error \[[0-9a-f]+\] .*HASH\(0x/, "object die: still logged");
}

# A code block that doesn't compile.  This used to skip the hook and print
# perl's syntax error, with the page path, straight into the page.
{
    my ($out, $status, $log) = run_block('my $x = ;');
    unlike($out, qr{/home/lj|syntax error}, "compile error: nothing internal in the page");
    like($out, qr/something went wrong/, "compile error: generic message");
    is($status, 500, "compile error: 500");
    like($log, qr{syntax error at /home/lj/htdocs/go\.bml line \d+}, "compile error: logged with page and line");
}

# show_raw_error is a debugging aid for site admins, not for anyone who can
# edit a URL.
{
    my ($out) = run_block($CRASH, get => { show_raw_error => 1 });
    unlike($out, qr{/home/lj|ip-10-0|selectrow_array}, "show_raw_error without the priv: generic");

    ($out, my $status) = run_block($CRASH, get => { show_raw_error => 1 }, priv => 1);
    like($out, qr/Can&#39;t call method &quot;selectrow_array&quot; on an undefined value/,
         "show_raw_error with siteadmin:serverview: raw die text, escaped");
    like($out, qr{/home/lj/htdocs/go\.bml}, "show_raw_error with the priv: path shown");

    ($out) = run_block($CRASH, priv => 1);
    unlike($out, qr/selectrow_array/, "admin without show_raw_error sees what visitors see");
}

# Dev servers keep showing the full error, escaped so a die message built from
# request input can't inject markup.
{
    my ($out) = run_block('die "bad user <script>alert(1)</script>";', dev => 1);
    like($out, qr/bad user &lt;script&gt;/, "dev: raw die text, escaped");
    unlike($out, qr/<script>/, "dev: no live markup from the die text");
    like($out, qr{at /home/lj/htdocs/go\.bml line \d+}, "dev: path shown");
}

# Errors meant for the visitor keep their own words.
{
    my ($out, $status) = run_block('LJ::Error::Test::TooBig->new->throw;');
    is($out, "<b>[Error: That picture is too big.]</b>", "user-caused error: its own message");
    is($status, 200, "user-caused error: not turned into a 500");
}

# If the hook itself breaks, the page still says nothing specific, and both
# failures are logged.
{
    my ($out, $status, $log) = run_block('LJ::Error::Test::BrokenRenderer->new->throw;');
    is($out, "<b>[Error running codeerror hook]</b>", "broken hook: fixed message");
    like($log, qr/BML codeerror hook died: renderer exploded/, "broken hook: hook failure logged");
    like($log, qr/while handling: LJ::Error::Test::BrokenRenderer/, "broken hook: original error logged");
}

# Without a codeerror hook at all, BML still keeps the die out of the page.
{
    my ($out, $status, $log) = run_block($CRASH, env => {});
    unlike($out, qr{/home/lj|selectrow_array}, "no hook: nothing internal in the page");
    like($log, $UNDEF_METHOD, "no hook: die logged");
}

# A working code block is unaffected.
{
    my ($out, $status, $log) = run_block('return "hello";');
    is($out, "hello", "working block: output unchanged");
    is($status, 200, "working block: status unchanged");
    is($log, "", "working block: nothing logged");
}
