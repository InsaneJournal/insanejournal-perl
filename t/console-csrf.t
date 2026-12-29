# -*-perl-*-
#
# Console CSRF guard test. The web admin console (htdocs/admin/console/index.bml)
# does NOT gate the whole endpoint on form_auth — that would break the
# self-service workflow where regular users POST self-scoped commands
# (ban/set/friend on their own journal) via external/scripted forms with no
# token. Instead, CSRF protection is per-command: any command whose
# can_execute() gates on a site privilege overrides
# LJ::Console::Command::requires_form_auth to return 1, and execute_safely()
# refuses it on the web path when no valid form_auth token accompanied the
# request.
#
# The default is fail-open (base requires_form_auth == 0), so a NEW
# privileged command added without the override would silently be
# CSRF-able. This test is the safety net for that: it asserts that every
# command whose can_execute source references a privilege check also
# declares `sub requires_form_auth { 1 }`. Pure source introspection — no
# LJ runtime required.
#
# Two checks (see the loop below): (1) commands whose can_execute gates on a
# site priv must declare requires_form_auth { 1 }; (2) "dual-mode" commands
# (can_execute { 1 } that escalate cross-account via an in-execute
# LJ::check_priv) must route that priv branch through $self->web_priv (or be
# read-only-exempt) so the privileged escalation requires a form_auth token
# on the web while the ownership/self-service path stays tokenless.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $cmd_dir = ($ENV{LJHOME} ? "$ENV{LJHOME}/cgi-bin" : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/../cgi-bin";
}) . "/LJ/Console/Command";

ok(-d $cmd_dir, "console command dir exists: $cmd_dir") or BAIL_OUT("no command dir");

# Extract the balanced body of `sub NAME { ... }` from $src, or undef.
sub sub_body {
    my ($src, $name) = @_;
    return undef unless $src =~ /sub\s+\Q$name\E\s*\{/g;
    my $i = pos($src);
    my $depth = 1;
    my $body = "";
    while ($i < length($src) && $depth > 0) {
        my $ch = substr($src, $i, 1);
        $depth++ if $ch eq "{";
        $depth-- if $ch eq "}";
        $body .= $ch if $depth > 0;
        $i++;
    }
    return $body;
}

# Allowlist: the number of RAW (non-web_priv) in-execute LJ::check_priv()
# calls that are known-acceptable per command, with justification. Authorizing
# escalations must instead route through $self->web_priv(); these entries cover
# uses that grant no state change. The COUNT is load-bearing: a NEW raw
# check_priv added to one of these files pushes the count over the allowance
# and trips the test (per-call, not per-file — so adding a second unprotected
# check_priv to a file that already uses web_priv is still caught).
my %raw_checkpriv_ok = (
    'BanList.pm'           => 1,  # read-only: lists bans on another journal, no state change
    'ChangeJournalType.pm' => 1,  # error-routing only ("must specify an owner"); real gate is can_manage
);

for my $path (sort glob("$cmd_dir/*.pm")) {
    my $name = File::Basename::basename($path);
    open my $fh, "<", $path or do { fail("read $name"); next; };
    local $/;
    my $src = <$fh>;
    close $fh;

    my $declares_rfa = $src =~ /sub\s+requires_form_auth\s*\{\s*1\s*\}/ ? 1 : 0;

    # Check 1 — pure-privileged: a can_execute that itself gates on a site
    # priv must declare requires_form_auth { 1 } (execute_safely blocks it on
    # the web without a token).
    my $can = sub_body($src, "can_execute");
    if (defined $can && $can =~ /\b(?:check_priv|has_priv|remote_has_priv)\b/) {
        ok($declares_rfa,
           "$name: priv-gated can_execute must declare requires_form_auth { 1 }");
    }

    # Check 2 — dual-mode: authorizing escalations inside execute() (can_execute
    # { 1 } commands that act cross-account) must route through $self->web_priv
    # (per-invocation token gate), NOT a raw LJ::check_priv. Enforced per-CALL by
    # counting raw LJ::check_priv( occurrences in execute(): web_priv() lives in
    # the base class so it contributes none, leaving only un-routed raw calls.
    # A file is OK if it declares requires_form_auth { 1 } (gated upstream) or
    # its raw count is within the justified allowlist. This catches a second
    # unprotected check_priv added to a file that already uses web_priv.
    my $exec = sub_body($src, "execute");
    if (defined $exec) {
        my $raw     = () = ($exec =~ /LJ::check_priv\s*\(/g);
        my $allowed = $raw_checkpriv_ok{$name} // 0;
        ok($declares_rfa || $raw <= $allowed,
           "$name: in-execute LJ::check_priv must route through web_priv "
           . "(raw=$raw allowed=$allowed; or requires_form_auth { 1 })");
    }
}
