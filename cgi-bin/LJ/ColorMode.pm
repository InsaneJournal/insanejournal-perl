package LJ::ColorMode;

# Color modes (dark, and two red-green color-vision palettes) layered on
# top of a site scheme rather than shipped as more schemes: one choice
# works with both the dropdown and sidebar layouts of Dramatic,
# Monodramatic and Worksafe, and the scheme picker doesn't triple in size.
#
# The choice is stored the way the scheme choice is: the `colormode`
# userprop for logged-in users (so it follows them between browsers) and
# the BMLcolormode cookie for everyone else. Only the .look files that
# emit <?colormodecss?> ever load the stylesheets, so any other scheme
# is unaffected by it.
#
# A stored setting is one of the modes, or "auto", "auto-deutan" or
# "auto-protan": follow the device's light/dark preference, using Dark
# when it asks for dark and Standard (or the red-green palette) otherwise.
# Browsers expose that preference to CSS but no color-vision one, so only
# the dark half can follow the device. The switch happens in the browser
# through media queries on the <link>s, so it tracks the device live and
# never needs the server to know which way it is set.

use strict;

our $COOKIE = 'BMLcolormode';
our $PROP   = 'colormode';

# Order is the order the picker shows them in.
my @MODES = (
    { mode => 'dark',
      title => 'Dark',
      des   => 'Light text on a dark background.' },
    { mode => 'deutan',
      title => 'Red-green, deuteranopia',
      des   => 'For the most common color blindness (weak or missing green cones).' },
    { mode => 'protan',
      title => 'Red-green, protanopia',
      des   => 'For weak or missing red cones, where reds also look dark.' },
);
my %IS_MODE = map { $_->{mode} => 1 } @MODES;
my %IS_SETTING = (%IS_MODE, '' => 1, 'auto' => 1, 'auto-deutan' => 1, 'auto-protan' => 1);

my $MEDIA_DARK = '(prefers-color-scheme: dark)';

# The schemes whose .look files carry <?colormodecss?>, by display name.
our @SUPPORTED_SCHEME_TITLES = qw(Dramatic Monodramatic Worksafe);

sub modes { return @MODES }

sub is_valid { my ($class, $mode) = @_; return defined $mode && $IS_MODE{$mode} ? 1 : 0 }

# Whether a stored value is one this code understands ('' included).
sub is_setting { my ($class, $s) = @_; return defined $s && $IS_SETTING{$s} ? 1 : 0 }

# Splits a setting into (light-time mode, follows device dark mode).
sub parse {
    my ($class, $setting) = @_;
    return ('', 0) unless $class->is_setting($setting);
    return ($1 // '', 1) if $setting =~ /^auto(?:-(\w+))?$/;
    return ($setting, 0);
}

sub compose {
    my ($class, $mode, $follow) = @_;
    return 'dark' if $mode eq 'dark';
    return $mode unless $follow;
    return $mode ? "auto-$mode" : 'auto';
}

# The setting to render this request with, or '' for the scheme's own colors.
# Same precedence as Apache::BML's scheme choice: a ?usecolormode= preview
# beats the account setting, which beats the cookie.
sub current {
    my $class = shift;

    my $preview = $BMLCodeBlock::GET{'usecolormode'};
    if (defined $preview && length $preview) {
        return '' if $preview eq 'standard';
        return $class->is_setting($preview) ? $preview : '';
    }

    return $class->saved;
}

# The reader's stored choice, ignoring any preview. Wrapped in eval like
# the scheme lookup, so a failure to load the remote falls back to the
# cookie instead of breaking the page.
sub saved {
    my $class = shift;

    my $remote_mode = eval {
        my $u = LJ::get_remote();
        $u ? $u->prop($PROP) : undef;
    };
    return $remote_mode if $class->is_setting($remote_mode) && length $remote_mode;

    my $cookie = $BML::COOKIE{$COOKIE};
    return $class->is_setting($cookie) ? $cookie : '';
}

# The /files/ stylesheets for a setting, in cascade order, as
# [ file, media query or undef ]. colormode.css reads tokens only a palette
# sets, so it must never be active without one: with "auto" alone it
# shares the dark palette's media query. With "auto-deutan" etc. the
# red-green palette stays unconditional and the dark one, linked after it,
# overrides every token when the device is dark; a browser that doesn't
# know the media query still gets a complete palette.
sub stylesheets {
    my ($class, $setting) = @_;
    my ($mode, $follow) = $class->parse($setting);
    return () unless $mode || $follow;

    my @files;
    if ($follow) {
        push @files, [ 'colormode.css', $mode ? undef : $MEDIA_DARK ];
        if ($mode) {
            push @files, [ 'colormode-cvd.css', undef ];
            push @files, [ "colormode-$mode.css", undef ];
        }
        push @files, [ 'colormode-dark.css', $MEDIA_DARK ];
        return @files;
    }

    push @files, [ 'colormode.css', undef ];
    push @files, [ 'colormode-cvd.css', undef ] if $mode eq 'deutan' || $mode eq 'protan';
    push @files, [ "colormode-$mode.css", undef ];
    return @files;
}

# Everything <?colormodecss?> puts in <head> for the current request.
sub head_html {
    my $class = shift;
    my $setting = $class->current or return '';
    my ($mode, $follow) = $class->parse($setting);

    my $ret = '';
    # Lets the browser draw scrollbars, buttons and the TinyMCE skin dark
    # (rte.js reads it) before any stylesheet has loaded.
    if ($mode eq 'dark') {
        $ret .= qq{<meta name="color-scheme" content="dark">\n};
    } elsif ($follow) {
        $ret .= qq{<meta name="color-scheme" content="light dark">\n};
    }
    $ret .= LJ::schemecss_link($_->[0], undef, undef, $_->[1]) . "\n"
        foreach $class->stylesheets($setting);
    return $ret;
}

# Save a choice ('' means the scheme's own colors). Mirrors how the scheme
# pickers store BMLschemepref: userprop when logged in, plus a cookie that
# lives as long as a long session does, or a year when logged out.
sub save {
    my ($class, $remote, $mode) = @_;
    $mode = '' unless $class->is_setting($mode);

    # LJ::set_userprop dies on a prop missing from userproplist, so until
    # that row exists the choice lives in the cookie alone rather than
    # failing the whole form.
    if ($remote && LJ::get_prop("user", $PROP)) {
        $remote->set_prop($PROP, $mode);
    }

    unless ($mode) {
        delete $BML::COOKIE{$COOKIE};
        return 1;
    }

    my $expires = time() + 365 * 86400;
    if ($remote) {
        my $sess = $remote->{'_session'} || {};
        # 0 makes it a browser-session cookie, as for a short login.
        $expires = ($sess->{'exptype'} || '') eq 'long' ? $sess->{'timeexpire'} : 0;
    }

    $BML::COOKIE{$COOKIE} = [ $mode, $expires, 1 ];
    return 1;
}

# Radio buttons plus the follow-the-device checkbox for the picker pages.
# $selected is the saved setting.
sub picker_html {
    my ($class, %opts) = @_;
    my $name = $opts{name} || 'colormode';
    my ($selected, $follow) = $class->parse($opts{selected});

    my $applies = join(', ', @SUPPORTED_SCHEME_TITLES[0 .. $#SUPPORTED_SCHEME_TITLES - 1])
                . ' and ' . $SUPPORTED_SCHEME_TITLES[-1];

    my $ret = "<div class='ij-colormode-picker' role='radiogroup' aria-label='Color mode'>";
    $ret .= "<p style='margin: 0.25em 0;'>Works with the $applies schemes, in both the dropdown and sidebar layouts.</p>";

    foreach my $m ({ mode => '', title => 'Standard', des => "The scheme's own colors." }, @MODES) {
        my $id = "colormode-" . ($m->{mode} || 'standard');
        $ret .= "<p style='margin: 0.25em 0;'>";
        $ret .= LJ::html_check({ type => 'radio', name => $name,
                                 value => $m->{mode} || 'standard', id => $id,
                                 selected => $selected eq $m->{mode} });
        $ret .= "<label for='$id'><b>" . LJ::ehtml($m->{title}) . "</b> &mdash; "
              . LJ::ehtml($m->{des}) . "</label></p>";
    }
    $ret .= "</div>";

    $ret .= "<p style='margin: 0.5em 0 0.25em 0;'>";
    $ret .= LJ::html_check({ type => 'checkbox', name => "${name}_follow", value => 1,
                             id => "${name}-follow", selected => $follow });
    $ret .= "<label for='${name}-follow'><b>Match my device</b> &mdash; use Dark whenever "
          . "my computer, phone or browser is set to dark mode, and the choice above the "
          . "rest of the time.</label></p>";
    return $ret;
}

# Turns the picker's posted radio value and checkbox back into a setting,
# or undef when the form didn't carry the picker at all.
sub from_post {
    my ($class, $value, $follow) = @_;
    return undef unless defined $value;
    $value = '' if $value eq 'standard';
    return undef unless $value eq '' || $class->is_valid($value);
    return $class->compose($value, $follow ? 1 : 0);
}

1;
