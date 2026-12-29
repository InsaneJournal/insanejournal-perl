#!/usr/bin/perl
#

require "$ENV{'LJHOME'}/cgi-bin/ljconfig.pl";

foreach (@LJ::LANGS, @LJ::LANGS_IN_PROGRESS) {
    BML::register_isocode(substr($_, 0, 2), $_);
    BML::register_language($_);
}

# set default path/domain for cookies
BML::set_config("CookieDomain" => $LJ::COOKIE_DOMAIN);
BML::set_config("CookiePath"   => $LJ::COOKIE_PATH);

BML::register_hook("startup", sub {
    my $r = Apache2::RequestUtil->request;
    my $uri = "bml" . $r->uri;
    unless ($uri =~ s/\.bml$//) {
        $uri .= ".index";
    }
    $uri =~ s!/!.!g;
    $r->notes->set("codepath", $uri);
});

# A code block that dies is a bug on our side.  The die text names server
# file paths and the host it ran on, and is often built from request input,
# so visitors get an apology with a reference and the full text goes to the
# error log under that reference, where a support report can be matched to it.
# The page answers 500 so the failure shows in the access log, which records
# only errors on prod, and so crawlers don't index it.
#
# Errors the code raises on purpose for the visitor (LJ::Error classes that
# are user_caused) keep their own message.  Dev servers, and site admins with
# siteadmin:serverview who add show_raw_error=1 to the URL, see the full text.
BML::register_hook("codeerror", sub {
    my $msg = shift;

    my $err = LJ::errobj($msg)       or return;
    eval { $err->log };

    # LJ::Error's default as_string hands back the object itself
    my $detail = eval { $err->as_string };
    $detail = "$msg" if ref $detail || !defined $detail || !length $detail;
    chomp $detail;
    $detail .= " \@ $LJ::SERVER_NAME" if $LJ::SERVER_NAME;

    my $ref = sprintf("%08x%04x", time(), int(rand(0x10000)));
    my $where = eval {
        my $r = BML::get_request();
        $r->method . " " . $r->hostname . $r->uri;
    } || "?";
    warn "BML code error [$ref] $where: $detail\n";

    my $show_raw = $LJ::IS_DEV_SERVER || ($BMLCodeBlock::GET{'show_raw_error'} && eval {
        LJ::check_priv(LJ::get_remote(), "siteadmin", "serverview");
    });
    return "<b>[Error: " . LJ::ehtml($detail) . "]</b>" if $show_raw;

    return "<b>[Error: " . $err->as_html . "]</b>" if eval { $err->user_caused };

    eval { BML::set_status(500) };
    return "<b>[Error: Sorry, something went wrong on our side and this part " .
        "of the page could not be shown. Please try again later. If it keeps " .
        "happening, contact support and quote reference $ref.]</b>";
});

if ($LJ::UNICODE) {
    BML::set_config("DefaultContentType", "text/html; charset=utf-8");
}

# register BML multi-language hook
BML::register_hook("ml_getter", \&LJ::Lang::get_text);

# include file handling
BML::register_hook('include_getter', sub {
    # simply call LJ::load_include, as it does all the work of hitting up
    # memcache/db for us and falling back to disk if necessary...
    my ($file, $source) = @_;
    $$source = LJ::load_include($file);
    return 1;
});

# Allow scheme override to be defined as a code ref or an explicit string value
BML::register_hook('default_scheme_override', sub {
    my $current_scheme = shift;

    my $override = $LJ::BML_SCHEME_OVERRIDE{$current_scheme};
    return LJ::conf_test($override) if defined $override;

    return LJ::conf_test($LJ::SCHEME_OVERRIDE);
});

# extra perl to insert at the beginning of a code block
# compilation
BML::register_hook("codeblock_init_perl", sub {
    return q{*errors = *BMLCodeBlock::errors;};
});

# now apply any local behaviors which may be defined
require "$ENV{'LJHOME'}/cgi-bin/lj-bml-init-local.pl"
    if -e "$ENV{'LJHOME'}/cgi-bin/lj-bml-init-local.pl";

1;
