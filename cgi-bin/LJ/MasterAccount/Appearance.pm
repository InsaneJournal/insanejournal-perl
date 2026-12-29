package LJ::MasterAccount::Appearance;

# A keyring's display choices for its own holder: the strip's colours, and the
# order its journals are listed in. Both are per keyring and seen by nobody else.
#
# The strip's colours: a fixed set of presets, one choice per keyring.
#
# Presets rather than a colour picker, because the strip carries text, a menu
# and a button, and every one of them has to stay readable on whatever
# background is chosen. Each preset is a complete set of colours chosen
# together, and t/master-strip-theme.t checks every pair against WCAG
# contrast -- 4.5:1 for text, 3:1 for borders and underlines -- so a preset
# added later cannot quietly be unreadable.
#
# The choice belongs to the keyring, not to a journal: it follows its holder
# across every journal and both sites, and nobody else ever sees it, because
# the strip is a frame from the keyring origin that the page cannot read.

use strict;
use LJ::MasterAccount;

sub _db { return LJ::MasterAccount::_db() }

our $DEFAULT = 'black';

# bg      the strip
# fg      text, link text, and text on controls
# muted   the label beside the menu
# line    separators and link underlines
# ctl     the menu and the button
# border  their outline
# hover   the button under the pointer
# scheme  what the browser draws native parts of the controls as
our @ORDER = qw(black charcoal navy forest plum burgundy lightgrey white sky sand);
our %THEMES = (
    black     => { bg => '#000000', fg => '#e6e6e6', muted => '#b8b8b8', line => '#8a8a8a',
                   ctl => '#1c1c1c', border => '#7a7a7a', hover => '#343434', scheme => 'dark' },
    charcoal  => { bg => '#2b2b2b', fg => '#f0f0f0', muted => '#c8c8c8', line => '#9a9a9a',
                   ctl => '#3a3a3a', border => '#8c8c8c', hover => '#4a4a4a', scheme => 'dark' },
    navy      => { bg => '#14213d', fg => '#f2f4f8', muted => '#c5cde0', line => '#8e9bbb',
                   ctl => '#22325a', border => '#7f8fb5', hover => '#2c3f70', scheme => 'dark' },
    forest    => { bg => '#173b2b', fg => '#f1f6f2', muted => '#c4d9cc', line => '#8fb39d',
                   ctl => '#22513c', border => '#7fa58e', hover => '#2b634a', scheme => 'dark' },
    plum      => { bg => '#3b1f3f', fg => '#f7f0f8', muted => '#dccbe0', line => '#b496ba',
                   ctl => '#4e2b54', border => '#a888af', hover => '#5f3566', scheme => 'dark' },
    burgundy  => { bg => '#4a1520', fg => '#faf1f2', muted => '#e6c9ce', line => '#c48f99',
                   ctl => '#5e1f2c', border => '#b88089', hover => '#722838', scheme => 'dark' },
    lightgrey => { bg => '#e9e9e9', fg => '#1a1a1a', muted => '#4a4a4a', line => '#6e6e6e',
                   ctl => '#ffffff', border => '#767676', hover => '#f0f0f0', scheme => 'light' },
    white     => { bg => '#ffffff', fg => '#1a1a1a', muted => '#4a4a4a', line => '#6e6e6e',
                   ctl => '#f3f3f3', border => '#767676', hover => '#e6e6e6', scheme => 'light' },
    sky       => { bg => '#dbeafe', fg => '#0f1f3d', muted => '#33466b', line => '#5a6f96',
                   ctl => '#ffffff', border => '#5a6f96', hover => '#eef4ff', scheme => 'light' },
    sand      => { bg => '#f3ead8', fg => '#2a2118', muted => '#55462f', line => '#7a6748',
                   ctl => '#fffaf0', border => '#7a6748', hover => '#f6eedd', scheme => 'light' },
);

# 'auto' has no colours of its own: it is black where the device asks for
# dark and white where it asks for light.
our %AUTO = (dark => 'black', light => 'white');

# Every choice a keyring can make, in the order they are offered.
sub choices { return ('auto', @ORDER) }

sub valid {
    my (undef, $key) = @_;
    return defined $key && ($key eq 'auto' || exists $THEMES{$key}) ? 1 : 0;
}

sub _memkey {
    my $masterid = shift;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless $masterid;
    return "$prefix:striptheme:$masterid";
}

# The keyring's choice, or the default. This is read on every page view of
# someone with a keyring, so it is cached; a failed read falls back to the
# default and is not cached, so the strip never breaks over a colour.
sub theme_for {
    my (undef, $masterid) = @_;
    return $DEFAULT unless LJ::MasterAccount->enabled && $masterid;
    my $key = _memkey($masterid);
    if ($key) {
        my $v = LJ::MemCache::get($key);
        return $v if LJ::MasterAccount::Appearance->valid($v);
    }
    my $dbh = _db() or return $DEFAULT;
    my $v = $dbh->selectrow_array(
        "SELECT strip_theme FROM master_account WHERE masterid=?", undef, $masterid);
    return $DEFAULT if $dbh->err;
    $v = $DEFAULT unless LJ::MasterAccount::Appearance->valid($v);
    LJ::MemCache::set($key, $v, 3600) if $key;
    return $v;
}

# Returns 1, or 0 if the choice is not one of ours or could not be stored.
sub set_theme {
    my (undef, $masterid, $choice) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    return 0 unless LJ::MasterAccount::Appearance->valid($choice);
    my $dbh = _db() or return 0;
    $dbh->do("UPDATE master_account SET strip_theme=? WHERE masterid=?",
             undef, $choice, $masterid);
    return 0 if $dbh->err;
    if (my $key = _memkey($masterid)) {
        LJ::MemCache::set($key, $choice, 3600);
    }
    return 1;
}

# --- the order journals are listed in ----------------------------------------
#
# 'recent' (newest linked first, the order links() keeps) or 'alpha' (by
# username). Recent is the default, so nobody's lists change unless they ask.
# Applied where the lists are built -- linked_users and switcher_entries -- so
# every list a keyring sees agrees.
our $DEFAULT_ORDER = 'recent';
our @ORDERS = qw(recent alpha);

sub valid_order {
    my (undef, $key) = @_;
    return (defined $key && grep { $_ eq $key } @ORDERS) ? 1 : 0;
}

sub _order_memkey {
    my $masterid = shift;
    my $prefix = LJ::MasterAccount->memcache_prefix or return undef;
    return undef unless $masterid;
    return "$prefix:journalorder:$masterid";
}

# Read on every strip render, so cached; a failed read falls back to the
# default and is not cached, the same as the strip's colours.
sub order_for {
    my (undef, $masterid) = @_;
    return $DEFAULT_ORDER unless LJ::MasterAccount->enabled && $masterid;
    my $key = _order_memkey($masterid);
    if ($key) {
        my $v = LJ::MemCache::get($key);
        return $v if LJ::MasterAccount::Appearance->valid_order($v);
    }
    my $dbh = _db() or return $DEFAULT_ORDER;
    my $v = $dbh->selectrow_array(
        "SELECT journal_order FROM master_account WHERE masterid=?", undef, $masterid);
    return $DEFAULT_ORDER if $dbh->err;
    $v = $DEFAULT_ORDER unless LJ::MasterAccount::Appearance->valid_order($v);
    LJ::MemCache::set($key, $v, 3600) if $key;
    return $v;
}

sub set_order {
    my (undef, $masterid, $choice) = @_;
    return 0 unless LJ::MasterAccount->enabled && $masterid;
    return 0 unless LJ::MasterAccount::Appearance->valid_order($choice);
    my $dbh = _db() or return 0;
    $dbh->do("UPDATE master_account SET journal_order=? WHERE masterid=?",
             undef, $choice, $masterid);
    return 0 if $dbh->err;
    if (my $key = _order_memkey($masterid)) {
        LJ::MemCache::set($key, $choice, 3600);
    }
    return 1;
}

# Puts a list in the keyring's chosen order. $name gives each item's username.
# Recent is the order the list already arrives in, so it is returned as is.
sub in_order {
    my (undef, $masterid, $list, $name) = @_;
    return $list unless LJ::MasterAccount::Appearance->order_for($masterid) eq 'alpha';
    return [ sort { lc($name->($a)) cmp lc($name->($b)) } @$list ];
}

sub _rules {
    my $t = shift;
    return "body{background:$t->{bg};color:$t->{fg}}" .
           ".kr-sep{color:$t->{line}}" .
           ".kr-strip a{color:$t->{fg};text-decoration-color:$t->{line}}" .
           ".kr-strip a:hover,.kr-strip a:focus{text-decoration-color:$t->{fg}}" .
           ".kr-strip label{color:$t->{muted}}" .
           ".kr-strip select,.kr-strip input[type=submit]{background:$t->{ctl};" .
           "color:$t->{fg};border:1px solid $t->{border}}" .
           ".kr-strip input[type=submit]:hover{background:$t->{hover}}" .
           ".kr-strip input.kr-linkish{color:$t->{fg};text-decoration-color:$t->{line}}" .
           ".kr-strip input.kr-linkish:hover{text-decoration-color:$t->{fg}}";
}

# The colour rules for the strip. Only ever built from the table above: an
# unknown choice gets the default, never anything taken from the request.
sub css {
    my (undef, $choice) = @_;
    $choice = $DEFAULT unless LJ::MasterAccount::Appearance->valid($choice);
    if ($choice eq 'auto') {
        my ($d, $l) = @THEMES{ @AUTO{qw(dark light)} };
        return ":root{color-scheme:light dark}" . _rules($d) .
               "\@media (prefers-color-scheme: light){" . _rules($l) . "}";
    }
    my $t = $THEMES{$choice};
    return ":root{color-scheme:$t->{scheme}}" . _rules($t);
}

1;
