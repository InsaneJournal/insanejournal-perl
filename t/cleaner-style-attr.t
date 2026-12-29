# -*-perl-*-
# Per-declaration style="" filtering in clean_event: a rejected declaration
# (out-of-flow position, script vectors) must not take the whole style
# attribute down with it.

use strict;
use Test::More 'no_plan';
use lib "$ENV{LJHOME}/cgi-bin";
require 'ljlib.pl';
require 'cleanhtml.pl';
use HTMLCleaner;

my $clean = sub {
    my $raw = shift;
    LJ::CleanHTML::clean_event(\$raw, {});
    return $raw;
};

my $style = sub {
    my $out = $clean->(qq{<img src="http://lj.example/a.png" style="$_[0]" />});
    return $out =~ /style="([^"]*)"/ ? $1 : undef;
};

# harmless declarations survive a rejected position (2026-07 support ticket)
my $got = $style->("width: 150px; height: 90px; border: 5px solid #203779; border-radius: 50%; box-shadow: 5px 5px 5px rgba(0, 0, 0, 0.5); position: absolute; top: 0; left: -5px; object-fit: cover;");
like($got, qr/border-radius: 50%/, "harmless declarations survive");
unlike($got, qr/position/, "position: absolute dropped");

# in-flow position values pass through
like($style->("position: relative; top: 2px;"), qr/position: relative/, "relative allowed");
like($style->("position: sticky; top: 0;"), qr/position: sticky/, "sticky allowed");

# out-of-flow position values are dropped, alone and with siblings
is($style->("position: absolute;"), undef, "all-bad style deletes attribute");
my $fixed = $style->("color: red; position: fixed;");
like($fixed, qr/color: red/, "siblings survive position: fixed");
unlike($fixed, qr/fixed/, "position: fixed dropped");

# allowlist blocks var() indirection
unlike($style->("--p: absolute; position: var(--p); color: red;"),
       qr/position/, "position: var() indirection dropped");

# former substring false-positives are no longer collateral damage
like($style->("table-layout: fixed; width: 100%;"),
     qr/table-layout: fixed/, "table-layout: fixed kept");
like($style->("background-attachment: fixed;"),
     qr/background-attachment: fixed/, "background-attachment: fixed kept");

# comment/backslash keyword splitting still caught
unlike($style->("posi/*x*/tion: absolute; color: red;"),
       qr/absolute/, "comment-split position caught");
unlike($style->("p\\osition: absolute; color: red;"),
       qr/absolute/, "backslash-split position caught");

# script vectors still dropped per-declaration
my $expr = $style->("width: expression(alert(1)); color: red;");
like($expr, qr/color: red/, "siblings survive expression()");
unlike($expr, qr/expression/, "expression() dropped");
unlike($style->("behavior: url(x.htc); color: red;"),
       qr/behavior/, "behavior dropped");

1;
