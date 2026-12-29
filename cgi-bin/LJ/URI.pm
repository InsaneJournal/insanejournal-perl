# This is a module for handling URIs
use strict;

package LJ::URI;
use Apache2::Const -compile => qw(OK DECLINED REDIRECT HTTP_NOT_MODIFIED
                         HTTP_MOVED_PERMANENTLY HTTP_MOVED_TEMPORARILY
                         M_TRACE M_OPTIONS);

# Takes an Apache $r and a path to BML filename relative to htdocs
sub bml_handler {
    my ($class, $r, $filename) = @_;

    $r->handler("modperl");
    $r->notes->set("bml_filename", "$LJ::HOME/htdocs/$filename");
    $r->push_handlers(PerlResponseHandler => \&Apache::BML::handler);
    return Apache2::Const::OK;
}

# Handle a URI. Returns response if success, undef if not handled
# Takes URI and Apache $r
sub handle {
    my ($class, $uri, $r) = @_;

    return undef unless $uri;

    # Patreon webhook receiver — POST-only, raw-body HMAC, lives in
    # LJ::Patreon (not BML, because we need access to the raw request
    # body before any decoding for signature verification). Registered
    # as a PerlResponseHandler — like bml_handler — so $r->print etc.
    # are legal (they aren't in the trans phase we're in here).
    # LJ::Patreon is site-specific and only present when the site provides it.
    if ($uri eq '/__patreon_webhook' && eval { require LJ::Patreon; 1 }) {
        $r->handler('modperl');
        $r->push_handlers(PerlResponseHandler => \&LJ::Patreon::handle_webhook);
        return Apache2::Const::OK;
    }

    # handle "RPC" URIs
    if (my ($rpc) = $uri =~ m!^.*/__rpc_(\w+)$!) {
        my $bml_handler_path = $LJ::AJAX_URI_MAP{$rpc};

        return LJ::URI->bml_handler($r, $bml_handler_path) if $bml_handler_path;
    }

    # handle normal URI mappings
    if (my $bml_file = $LJ::URI_MAP{$uri}) {
        return LJ::URI->bml_handler($r, $bml_file);
    }

    # handle URI redirects
    if (my $url = $LJ::URI_REDIRECT{$uri}) {
        return Apache::LiveJournal::redir($r, $url, Apache2::Const::HTTP_MOVED_TEMPORARILY);
    }

    return undef;
}

1;
