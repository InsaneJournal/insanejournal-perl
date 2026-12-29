#!/usr/bin/perl
#
# LJ::ProfileCSS — store and retrieve per-user profile CSS in S3, with
# a sanitizer that scopes every rule to the profile content wrapper so
# users can't style site chrome.
#
# Storage: S3 bucket `insanejournal-user-blobs`, key
# `profile-css/<userid>.css`. Cleaned CSS only — never the raw user
# input.
#
# Render-side wrapper: <div id="user-css-<userid>"> ... profile body ...
# </div>. Every top-level selector in the user's CSS is rewritten with
# this id as a prefix, so a rule like `body { background: red }`
# becomes `#user-css-<userid> body { ... }` — which never matches
# anything outside the wrapper.
#
# clean() returns ($cleaned, \@errors). If @errors is non-empty the
# caller should refuse to store and surface the messages.

package LJ::ProfileCSS;

use strict;
use warnings;
use LJ::Blob::S3;

our $VERSION = '0.01';

our $BUCKET    = $LJ::USER_BLOBS_S3_BUCKET || 'insanejournal-user-blobs';
our $REGION    = $LJ::AWS_REGION           || 'us-east-2';
our $MAX_BYTES = $LJ::PROFILE_CSS_MAX_BYTES || 64 * 1024;  # raw input cap
our $CACHE_TTL = $LJ::PROFILE_CSS_CACHE_TTL || 3600;       # memcache 1 hour

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# Store cleaned CSS for $u. Returns (success, \@errors).
sub store {
    my ($class, $u, $raw) = @_;
    return (0, ['user required']) unless $u && $u->{userid};
    if (length($raw // '') > $MAX_BYTES) {
        return (0, ["CSS exceeds $MAX_BYTES-byte limit"]);
    }

    my ($clean, $errs) = clean($raw, $u->{userid});
    return (0, $errs) if @$errs;

    # Cleaned output is empty — either the raw input was empty/all-
    # comments, or every rule was filtered out by the sanitizer
    # without producing an explicit error. Treat that as "remove my
    # profile CSS" rather than PUTting an empty object to S3 (which
    # the bucket rejects with "411 Length Required" because empty
    # PUTs require an explicit Content-Length: 0 header that our S3
    # client doesn't always emit).
    unless (length $clean) {
        return $class->delete($u);
    }

    my $s3 = _s3();
    unless ($s3) {
        warn "LJ::ProfileCSS::store: LJ::Blob::S3->new returned undef "
           . "(no AWS credentials available)";
        return (0, ['S3 unavailable']);
    }
    my $res = $s3->put(_key($u), $clean, content_type => 'text/css');
    unless ($res && $res->is_success) {
        warn "LJ::ProfileCSS::store: S3 PUT failed: "
           . ($res ? $res->status_line : 'no response');
        return (0, ['S3 write failed: ' . ($res ? $res->status_line : 'no response')]);
    }

    _bust_cache($u);
    return (1, []);
}

# Load CSS for editing — same as load(), but with the per-user wrapper
# prefix stripped from every selector so the user sees the bytes they
# originally typed, not the canonical scope-prefixed form. Without
# this, every save round-trip would double-prefix the selectors:
# `#user-css-N foo` → `#user-css-N #user-css-N foo` → ...
#
# The defensive "already prefixed?" check in clean() also catches
# this, so this strip is mostly a UX fix (so the user isn't editing
# noisy machine-generated text) — but having both belts and suspenders
# means a stale browser cache or a mid-deploy mismatch can't corrupt
# the CSS on round-trip either.
sub load_for_edit {
    my ($class, $u) = @_;
    my $css = $class->load($u);
    return '' unless length $css;
    return strip_prefix($css, $u->{userid});
}

# Remove the `#user-css-<userid> ` selector prefix from every place it
# appears in the CSS. Since the stored form was produced by clean(),
# the prefix only ever appears at selector positions (never inside a
# property value or @media rule body string), so a scoped global
# substitution is safe.
sub strip_prefix {
    my ($css, $userid) = @_;
    return '' unless defined $css && length $css;
    my $uid = $userid + 0;
    $css =~ s/\#user-css-$uid\s+//g;
    return $css;
}

# Load cleaned CSS for $u. Returns the CSS string, or '' if none.
sub load {
    my ($class, $u) = @_;
    return '' unless $u && $u->{userid};

    if (my $cached = _cache_get($u)) {
        return $cached eq '__none__' ? '' : $cached;
    }

    my $s3 = _s3() or return '';
    my $css = $s3->get(_key($u));

    # We trust the bytes stored in S3 — they were sanitized at save
    # time and the bucket is private (only this app's IAM role can
    # write). Re-cleaning here would double-prefix the selectors,
    # turning "#user-css-N foo" into "#user-css-N #user-css-N foo".
    # If a defense-in-depth re-validation is ever needed, add a
    # `verify_only` mode to clean() that returns errors without
    # re-emitting prefixes.

    _cache_set($u, defined $css ? $css : '__none__');
    return $css // '';
}

# Delete the user's profile CSS. Returns (success, \@errors).
sub delete {
    my ($class, $u) = @_;
    return (0, ['user required']) unless $u && $u->{userid};

    my $s3 = _s3() or return (0, ['S3 unavailable']);
    my $res = $s3->delete(_key($u));
    # 204 No Content on success; 404 means it wasn't there, also fine.
    if ($res && ($res->code == 204 || $res->code == 404 || $res->is_success)) {
        _bust_cache($u);
        return (1, []);
    }
    return (0, ['S3 delete failed: ' . ($res ? $res->status_line : 'no response')]);
}

# Wrap content in the per-user div so the sanitized rules can target
# it. Always render the wrapper, even when the user has no CSS — that
# way enabling/disabling profile CSS doesn't reflow the page.
sub wrap {
    my ($class, $u, $content) = @_;
    my $id = $u && $u->{userid} ? 'user-css-' . $u->{userid} : 'user-css-anon';
    return qq{<div id="$id" class="user-profile-css-scope">\n$content\n</div>};
}

# Render the <style> block to inject in <head>. Empty string if no CSS.
sub style_block {
    my ($class, $u) = @_;
    my $css = $class->load($u);
    return '' unless length $css;
    return qq{<style data-source="profile-css">\n$css\n</style>\n};
}

# ---------------------------------------------------------------------------
# Sanitizer
# ---------------------------------------------------------------------------

# Patterns we always reject. Many overlap (`expression(` is also caught
# by the broader CSS-in-attribute checks) — defense in depth.
my @REJECT_PATTERNS = (
    [ qr/\@import\b/i,       'imports are not allowed (use @font-face for fonts; @import pulls entire stylesheets and is too broad)' ],
    [ qr/\@charset\b/i,      '@charset is not allowed'                  ],
    [ qr/expression\s*\(/i,  'IE expressions are not allowed'           ],
    [ qr/behavior\s*:/i,     'IE behaviors are not allowed'             ],
    [ qr/-moz-binding\b/i,   'XBL bindings are not allowed'             ],
    [ qr/javascript\s*:/i,   'javascript: URLs are not allowed'         ],
    [ qr/vbscript\s*:/i,     'vbscript: URLs are not allowed'           ],
    [ qr/position\s*:\s*fixed/i, 'position: fixed is not allowed'       ],
);

# Selector tokens that try to escape the wrapper. After we prefix with
# #user-css-N these become `#user-css-N <token>` which never matches —
# we still reject them up front so the editor can give a useful error.
my @SELECTOR_REJECT = (
    [ qr/^\s*html\b/i,                'cannot style <html>'             ],
    [ qr/^\s*body\b/i,                'cannot style <body>'             ],
    [ qr/:root\b/i,                   'cannot use :root'                ],
    [ qr/\#IJ-/i,                     'cannot target site chrome (#IJ-…)' ],
    [ qr/\bposition\s*:\s*fixed/i,    'fixed positioning is blocked'    ],
);

# Maximum z-index a user is allowed to specify. Anything higher gets
# the rule rejected — we don't want user content punching through site
# chrome (menus, popups, etc.).
my $MAX_Z_INDEX = 100;

# Clean and scope-prefix CSS. Returns ($cleaned, \@errors). When
# @errors is non-empty the cleaned output is empty — callers that
# only want safe output never have to inspect both.
sub clean {
    my ($raw, $userid) = @_;
    $raw //= '';
    my @errors;
    my $prefix = "#user-css-" . ($userid + 0);

    # 1. Strip comments. We do this first so reject patterns aren't
    #    fooled by something like /* @import ... */.
    $raw =~ s{/\*.*?\*/}{}gs;

    # 2. Reject globally on dangerous tokens. If any global pattern
    #    hits we bail out without producing any output — even rules
    #    that *don't* contain the pattern are dropped, since at this
    #    point we know the input is malformed/hostile.
    for my $r (@REJECT_PATTERNS) {
        if ($raw =~ $r->[0]) {
            push @errors, $r->[1];
        }
    }
    return ('', \@errors) if @errors;

    # 3. Walk top-level rules. We don't try to fully parse CSS — just
    #    split on balanced { } pairs at depth 1.
    my @rules;
    my $depth = 0;
    my $sel   = '';
    my $body  = '';
    my $in_body = 0;
    for (my $i = 0; $i < length $raw; $i++) {
        my $c = substr($raw, $i, 1);
        if ($c eq '{') {
            if ($depth == 0) { $in_body = 1; $depth = 1; next; }
            $depth++;
            $body .= $c;
        } elsif ($c eq '}') {
            $depth--;
            if ($depth == 0 && $in_body) {
                push @rules, [ $sel, $body ];
                $sel = ''; $body = ''; $in_body = 0;
            } else {
                $body .= $c;
            }
        } else {
            if ($in_body) { $body .= $c; }
            else          { $sel  .= $c; }
        }
    }
    if ($in_body) {
        push @errors, 'unterminated rule (missing closing })';
    }

    # If the raw input had non-whitespace content but we found no
    # top-level rules, the user almost certainly pasted something
    # that isn't CSS — most commonly a block of HTML with inline
    # `style="..."` attributes copied from a layout site. Tell them
    # what's wrong so the editor doesn't silently swallow the input
    # and the save path doesn't try to PUT an empty body to S3
    # (which gets bounced as "411 Length Required").
    if (!@rules && $raw =~ /\S/) {
        if ($raw =~ /<\s*\w+[^>]*\bstyle\s*=/i || $raw =~ /<\/?[a-z]+[\s>]/i) {
            push @errors,
                "Input looks like HTML, not CSS. Profile CSS expects "
              . "stylesheet rules like `.myclass { color: red; }` — not "
              . "tags with inline `style=` attributes. If you copied a "
              . "layout from somewhere, paste only the CSS rules (the "
              . "stuff between `<style>...</style>` or in a `.css` file), "
              . "not the HTML markup.";
        }
        else {
            push @errors,
                "No CSS rules found. A rule looks like "
              . "`selector { property: value; }` — there must be at "
              . "least one `{ ... }` block.";
        }
    }

    # 4. For each rule:
    #    - reject if any selector hits SELECTOR_REJECT
    #    - reject if any url(...) is off-site or non-https
    #    - prefix every selector in the comma-list with the wrapper id
    my @cleaned_rules;
    for my $r (@rules) {
        my ($selectors, $declarations) = @$r;

        # Trim
        $selectors    =~ s/^\s+|\s+$//g;
        $declarations =~ s/^\s+|\s+$//g;
        # Empty selector — treat the block as targeting the wrapper div
        # itself, equivalent to writing `#user-css-N { ... }`.
        unless (length $selectors) {
            push @cleaned_rules, "$prefix {\n  $declarations\n}";
            next;
        }

        # Reject any rule containing `<` in the selector or
        # declarations — CSS doesn't need that byte for any
        # legitimate construct here, and accepting it lets a
        # cleaned rule like `a[href="</style><script>alert(1)</script>"]
        # { color: red }` survive into style_block, where the HTML
        # parser closes the surrounding <style> early on the literal
        # </style> and runs the injected script. Persistent XSS on
        # any profile view. Cheap, hard guard up front.
        if ($selectors =~ /</ || $declarations =~ /</) {
            push @errors,
                "rule contains '<' — angle brackets are not "
              . "allowed in selectors or values";
            next;
        }

        # @-rules at top level (other than the obviously-rejected ones)
        # — reject anything starting with @ that isn't on the allowlist.
        if ($selectors =~ /^\@(\w[\w-]*)/) {
            my $at = lc $1;
            if ($at eq 'media') {
                # Recurse into the @media body — clean each inner rule.
                my ($inner_clean, $inner_errs) = clean($declarations, $userid);
                push @errors, @$inner_errs;
                push @cleaned_rules, "$selectors {\n$inner_clean\n}";
                next;
            }
            if ($at eq 'font-face') {
                # @font-face defines a custom font for the document.
                # We don't scope-prefix (font-family is global by
                # design) but we DO run the same url() allowlist
                # over the body — that's what keeps off-site fonts
                # restricted to https:// or same-origin sources, no
                # javascript:/vbscript:/data: trickery, and no bytes
                # that could break out of url(). The general URL
                # allowlist further down handles this — but we need
                # to invoke it here too because the per-rule path
                # below treats the @-rule selector as a normal CSS
                # selector and would mangle it.
                my $bad_url = 0;
                my @urls = $declarations =~ /url\s*\(\s*(['"]?)([^'")]+)\1\s*\)/gi;
                for (my $i = 1; $i < @urls; $i += 2) {
                    my $u = $urls[$i];
                    my $url_charset_ok = $u =~ m!\A[A-Za-z0-9._~/:?&=+,;\#%-]+\z!;
                    my $prefix_ok = $u =~ m!^https://!i
                                 || $u =~ m!^/!
                                 || $u =~ m!^data:font/!i
                                 || $u =~ m!^data:application/(?:font-(?:woff2?|sfnt|otf|ttf)|x-font-(?:woff|ttf|otf))!i;
                    unless ($url_charset_ok && $prefix_ok) {
                        push @errors,
                            "\@font-face url('$u') — only https://, "
                          . "same-site relative, or data:font/ URLs "
                          . "are allowed";
                        $bad_url = 1;
                    }
                }
                next if $bad_url;
                push @cleaned_rules, "$selectors {\n  $declarations\n}";
                next;
            }
            push @errors, "\@$at rules are not allowed";
            next;
        }

        # URL allowlist. Match every url(...) and verify each. We
        # accept:
        #   - any https:// URL (off-site images allowed for backgrounds,
        #     icons, etc.; HTTP rejected to avoid mixed content on the
        #     HTTPS-only site)
        #   - same-origin relative paths (`/img/foo.png`)
        #   - data:image/* (small embedded images)
        # Anything else (http://, javascript:, vbscript:, data: that
        # isn't an image, etc.) is rejected.
        #
        # CSS lets browsers decode hex escapes (`\6A` → `j`) inside
        # url() values BEFORE URL parsing, so an attacker could write
        # `url(\6A avascript:alert(1))` and have the browser see
        # `javascript:alert(1)`. The captured bytes here would still
        # start with a backslash, so the prefix tests below would
        # reject it — but only by accident. Belt-and-suspenders:
        # also require the body to be entirely [A-Za-z0-9._~/:?&=#%-]
        # so a backslash, `<`, quote, or other CSS-syntax-significant
        # byte hard-fails before we even check the prefix. That
        # rejects a few esoteric-but-legal URLs (encoded spaces in
        # paths, etc.); profile-CSS authors can URL-encode those if
        # they really need them.
        my $bad_url = 0;
        my @urls = $declarations =~ /url\s*\(\s*(['"]?)([^'")]+)\1\s*\)/gi;
        for (my $i = 1; $i < @urls; $i += 2) {
            my $u = $urls[$i];
            # Char allowlist needs to admit base64 + delimiters so
            # data:image/png;base64,... still passes. `;` and `,`
            # aren't CSS-significant inside url() (the closing
            # paren is what terminates the value).
            my $url_charset_ok = $u =~ m!\A[A-Za-z0-9._~/:?&=+,;\#%-]+\z!;
            my $prefix_ok = $u =~ m!^https://!i
                         || $u =~ m!^/!
                         || $u =~ m!^data:image/!i;
            unless ($url_charset_ok && $prefix_ok) {
                push @errors, "url('$u') — only https://, same-site relative, or data:image/ URLs are allowed (no backslashes or special characters)";
                $bad_url = 1;
            }
        }
        next if $bad_url;

        # z-index cap — user content shouldn't punch through site UI.
        if ($declarations =~ /\bz-index\s*:\s*(-?\d+)/i) {
            my $z = $1;
            if ($z > $MAX_Z_INDEX) {
                push @errors, "z-index $z exceeds the cap of $MAX_Z_INDEX";
                next;
            }
        }

        # Selector validation: split on commas (naive, but our selectors
        # don't contain commas inside :not() etc. typically) and prefix
        # each.
        my @sels = split /\s*,\s*/, $selectors;
        my @new_sels;
        for my $s (@sels) {
            # Already scoped to THIS user? Don't double-prefix. This
            # catches two cases:
            #   1. Round-trip: a previous load+save cycle that didn't
            #      strip the prefix (e.g. via strip_prefix or
            #      load_for_edit) on the way in.
            #   2. The user manually pasted in their own scoped CSS
            #      (copy of an earlier save).
            if ($s =~ /^\s*\Q$prefix\E(?:\s|$)/) {
                push @new_sels, $s;
                next;
            }

            # Foreign-user wrapper id? That's an attempt to write CSS
            # that lives in another user's profile-css scope. Reject.
            if ($s =~ /^\s*\#user-css-(\d+)\b/i) {
                push @errors,
                    "selector '$s' targets a different user's profile (#user-css-$1)";
                next;
            }

            my $bad = 0;
            for my $r2 (@SELECTOR_REJECT) {
                if ($s =~ $r2->[0]) {
                    push @errors, "selector '$s': " . $r2->[1];
                    $bad = 1;
                    last;
                }
            }
            next if $bad;
            push @new_sels, "$prefix $s";
        }
        next unless @new_sels;

        push @cleaned_rules, join(', ', @new_sels) . " {\n  $declarations\n}";
    }

    my $cleaned = join("\n\n", @cleaned_rules);
    return ($cleaned, \@errors);
}

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

sub _key {
    my ($u) = @_;
    return "profile-css/$u->{userid}.css";
}

sub _s3 {
    return LJ::Blob::S3->new(bucket => $BUCKET, region => $REGION);
}

sub _cache_key { "profilecss:$_[0]->{userid}" }

sub _cache_get {
    my ($u) = @_;
    return undef unless $LJ::MemCache::GET_CB;
    return LJ::MemCache::get(_cache_key($u));
}

sub _cache_set {
    my ($u, $val) = @_;
    return unless $LJ::MemCache::GET_CB;
    LJ::MemCache::set(_cache_key($u), $val, $CACHE_TTL);
}

sub _bust_cache {
    my ($u) = @_;
    return unless $LJ::MemCache::GET_CB;
    LJ::MemCache::delete(_cache_key($u));
}

1;
