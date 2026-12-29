package LJ::Captcha::Turnstile;

# Thin wrapper around Cloudflare Turnstile. Keys come from ljconfig:
#   $LJ::TURNSTILE_SITEKEY  — public, embedded in the page
#   $LJ::TURNSTILE_SECRET   — private, used for server-side verify
# If either is unset we treat the captcha as not-configured and return
# is_valid => 1 so the signup flow still works in dev/test environments
# that have not provisioned keys.

use strict;
use LWP::UserAgent ();
use JSON::PP ();

my $VERIFY_URL = 'https://challenges.cloudflare.com/turnstile/v0/siteverify';

# HTML to embed in the form. Caller is responsible for including the
# Turnstile script tag once on the page — we emit it alongside the widget
# so a single captcha works without extra plumbing.
sub get_html {
    return '' unless $LJ::TURNSTILE_SITEKEY;
    my $sitekey = LJ::ehtml($LJ::TURNSTILE_SITEKEY);
    return qq{<script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer></script>}
         . qq{<div class="cf-turnstile" data-sitekey="$sitekey"></div>};
}

# Verify a submitted token. Returns a hashref with is_valid => 0|1.
# The form submits the token in the 'cf-turnstile-response' field, which
# is what Cloudflare's widget populates by default.
sub verify {
    my ($class, $remote_ip, $token) = @_;
    unless ($LJ::TURNSTILE_SECRET) {
        # Fail CLOSED — a missing secret means somebody fat-fingered
        # ljconfig or shipped a deploy with the wrong env. Better to
        # block posting than to let unverified submissions through.
        warn "TURNSTILE MISCONFIG — \$LJ::TURNSTILE_SECRET unset; failing CLOSED";
        return { is_valid => 0, misconfigured => 1 };
    }
    return { is_valid => 0 } unless defined $token && length $token;

    my $ua = LWP::UserAgent->new(timeout => 5);
    my $resp = $ua->post($VERIFY_URL, {
        secret   => $LJ::TURNSTILE_SECRET,
        response => $token,
        remoteip => $remote_ip,
    });
    unless ($resp->is_success) {
        # Distinguish "client-side transport failure" (DNS, connect
        # refused, timeout, no route) from "got a real HTTP response
        # that wasn't 200" (Cloudflare 5xx, 4xx, etc.). The LWP signal
        # is the Client-Warning header — `Internal response` indicates
        # LWP itself synthesised the response because it never got
        # bytes back from the server. This is the documented
        # mechanism; it does not depend on the wording of
        # $resp->status_line, which has changed across LWP versions
        # in the past.
        #
        # Fail OPEN on transport failure so a transient connectivity
        # problem doesn't lock every commenter out. A CloudWatch alarm
        # on the silent-bypass metric covers visibility.
        # Fail CLOSED on any real HTTP error from Cloudflare — those
        # are intentional rejections, not network issues.
        my $client_warning = $resp->header('Client-Warning') // '';
        my $is_transport_error = $client_warning eq 'Internal response';

        if ($is_transport_error) {
            warn "TURNSTILE NETWORK ERROR — siteverify unreachable, failing OPEN: "
               . ($resp->status_line // '?');
            return { is_valid => 1, network_error => 1 };
        }

        warn "Turnstile siteverify HTTP failure: " . $resp->status_line
           . " / " . substr($resp->decoded_content // '', 0, 200);
        return { is_valid => 0 };
    }

    my $data = eval { JSON::PP::decode_json($resp->decoded_content) };
    if ($@ || !$data) {
        warn "Turnstile siteverify JSON parse error: $@";
        return { is_valid => 0 };
    }
    unless ($data->{success}) {
        warn "Turnstile siteverify rejected: "
           . join(',', @{$data->{'error-codes'} || []});
        return { is_valid => 0 };
    }

    # Hostname assertion. Without this, anyone who embeds our public
    # sitekey on their own page can generate Turnstile tokens that
    # pass our siteverify — they get our captcha bypass for free.
    # Cloudflare reports the hostname of the page that issued the
    # token in $data->{hostname}; require it to be one of our
    # configured domains or a subdomain thereof.
    #
    # Wildcard-safe: we accept any FQDN that exact-matches or
    # ends in `.<domain>` for each domain in @LJ::TURNSTILE_HOSTNAMES
    # (or the legacy fallback list of $LJ::DOMAIN + $LJ::DOMAIN_WEB).
    # Skipped on dev servers so localhost-issued tokens still verify.
    unless ($LJ::IS_DEV_SERVER) {
        my @ok = @LJ::TURNSTILE_HOSTNAMES
              ? @LJ::TURNSTILE_HOSTNAMES
              : grep { defined && length } ($LJ::DOMAIN, $LJ::DOMAIN_WEB);
        my $hn = $data->{hostname} // '';
        my $hn_ok = grep { $hn eq $_ || $hn =~ /\.\Q$_\E\z/i } @ok;
        unless ($hn_ok) {
            warn "Turnstile siteverify hostname mismatch: got '$hn', "
               . "expected one of: " . join(',', @ok);
            return { is_valid => 0 };
        }
    }

    return { is_valid => 1 };
}

1;
