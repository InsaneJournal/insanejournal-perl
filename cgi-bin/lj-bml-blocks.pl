#!/usr/bin/perl
#
    
require "$ENV{'LJHOME'}/cgi-bin/ljconfig.pl";

BML::register_block("DOMAIN", "S", $LJ::DOMAIN);
BML::register_block("IMGPREFIX", "S", $LJ::IMGPREFIX);
BML::register_block("STATPREFIX", "S", $LJ::STATPREFIX);
BML::register_block("SITEROOT", "S", $LJ::SITEROOT);
BML::register_block("SITENAME", "S", $LJ::SITENAME);
BML::register_block("ADMIN_EMAIL", "S", $LJ::ADMIN_EMAIL);
BML::register_block("SUPPORT_EMAIL", "S", $LJ::SUPPORT_EMAIL);
BML::register_block("CHALRESPJS", "", $LJ::COMMON_CODE{'chalresp_js'});
BML::register_block("JSPREFIX", "S", $LJ::JSPREFIX);
BML::register_block("FILEPREFIX", "S", $LJ::FILEPREFIX);
# SSLIMGPREFIX / SSLSTATPREFIX / SSLROOT / SSLJSPREFIX blocks removed:
# the site is HTTPS-only, the SSL-prefixed scheme variables held the
# same values as their plain counterparts. Any scheme that referenced
# <?sslroot?> etc. has been migrated to <?siteroot?> etc.

# dynamic blocks to implement calling our ljuser function to generate HTML
#    <?ljuser banana ljuser?>
#    <?ljcomm banana ljcomm?>
#    <?ljuserf banana ljuserf?>
BML::register_block("LJUSER", "DS", sub { LJ::ljuser($_[0]->{DATA}); });
BML::register_block("LJCOMM", "DS", sub { LJ::ljuser($_[0]->{DATA}); });
BML::register_block("LJUSERF", "DS", sub { LJ::ljuser($_[0]->{DATA}, { full => 1 }); });

# dynamic needlogin block, needs to be dynamic so we can get at the full URLs and
# so we can translate it
BML::register_block("NEEDLOGIN", "", sub {
    my $loginwidget = LJ::Widget::Login->render(get_ret => 0, ret_cur_page => 1);
    return qq {
        <div><b>You must be logged in to view this page</b></div>
        <div style="margin: 5px;">$loginwidget</div>
    };
});

{
    my $dl = "<a href=\"$LJ::FILEPREFIX/%%DATA%%\">HTTP</a>";
    BML::register_block("DL", "DR", $dl);
}

if ($LJ::UNICODE) {
    BML::register_block("METACTYPE", "S", '<meta http-equiv="Content-Type" content="text/html; charset=utf-8">')
} else {
    BML::register_block("METACTYPE", "S", '<meta http-equiv="Content-Type" content="text/html">')
}

# Versioned <link> for /files/<name>.css. Scheme .look templates
# previously hardcoded <link href="<?siteroot?>/files/X.css"> with
# no cache-busting query, so when we ship CSS changes browsers keep
# serving the old file from disk cache for weeks. This block stats
# the file at request time and appends ?v=<mtime> so a redeploy
# breaks the cache automatically — same pattern res_includes() uses
# for /js and /stc resources.
#
#   <?schemecss worksafe.css schemecss?>
#
# An optional second word inside the data lets a scheme tag the
# link with title= and rel="alternate stylesheet" (used by the
# "Add/Remove Tweak" alternate stylesheets):
#
#   <?schemecss minustweak.css|alt|Remove Tweak schemecss?>
{
    my %_schemecss_mtime_cache;

    sub LJ::schemecss_link {
        my ($file, $rel_kind, $title, $media) = @_;
        return '' unless defined $file;
        $file =~ s/^\s+|\s+$//g;
        return '' unless $file =~ m!^[A-Za-z0-9._-]+\.css$!;

        my $abs = "$LJ::HOME/htdocs/files/$file";
        my $mt  = $_schemecss_mtime_cache{$abs};
        unless (defined $mt) {
            $mt = (stat $abs)[9] || 0;
            $_schemecss_mtime_cache{$abs} = $mt;
        }

        my $href = "$LJ::FILEPREFIX/" . $file;
        $href .= "?v=$mt" if $mt;

        my $rel = ($rel_kind && $rel_kind eq 'alt')
                  ? 'alternate stylesheet'
                  : 'stylesheet';
        my $title_attr = ($title && length $title)
                         ? ' title="' . LJ::ehtml($title) . '"'
                         : '';

        my $media_attr = ($media && length $media)
                         ? ' media="' . LJ::ehtml($media) . '"'
                         : '';

        return qq{<link href="$href"$title_attr$media_attr rel="$rel" type="text/css">};
    }

    BML::register_block("SCHEMECSS", "DS", sub {
        my $data = $_[0]->{DATA};
        return '' unless defined $data && length $data;
        return LJ::schemecss_link(split /\|/, $data, 3);
    });
}

# The reader's color mode stylesheets (see LJ::ColorMode). Goes last in
# <head>, after LJ::res_includes(), so it overrides the stc/ sheets too.
#
#   <?colormodecss?>
require LJ::ColorMode;
BML::register_block("COLORMODECSS", "S", sub { LJ::ColorMode->head_html });


1;
