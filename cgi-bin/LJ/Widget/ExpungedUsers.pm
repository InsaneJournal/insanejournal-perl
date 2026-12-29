package LJ::Widget::ExpungedUsers;

use strict;
use base qw(LJ::Widget);
use Carp qw(croak);

use Class::Autouse qw(LJ::ExpungedUsers);

our $PAGE_SIZE = 200;
my @MAXLENS = (3, 4, 5, 6, 8, 10, 12);

sub need_res {
    return qw( stc/widgets/expungedusers.css );
}

# Filters come from the query string, so a filtered page can be bookmarked,
# shared and paged through.
sub render_body {
    my $class = shift;
    my %opts = @_;

    my $get = delete $opts{get} || {};
    croak "invalid arguments: " . join(",", keys %opts)
        if %opts;

    my %f = $class->clean_filters($get);

    my $ret = $class->filter_form(%f);
    if (length $f{user}) {
        $ret .= $class->search_by_user($f{user});
    } else {
        $ret .= $class->list(%f);
    }
    $ret .= $class->purchase_button;
    return $ret;
}

sub clean_filters {
    my ($class, $get) = @_;
    my %f;
    $f{letter}   = lc(defined $get->{letter} ? $get->{letter} : '');
    $f{letter}   = '' unless $f{letter} =~ /^[a-z0]$/;
    $f{plain}    = $get->{plain} ? 1 : 0;
    $f{maxlen}   = int($get->{maxlen} || 0);
    $f{maxlen}   = 0 unless grep { $_ == $f{maxlen} } @MAXLENS;
    ($f{contains} = lc($get->{contains} || '')) =~ s/[^a-z0-9_]//g;
    $f{contains} = substr($f{contains}, 0, 15);
    $f{sort}     = ($get->{sort} || '') eq 'az' ? 'az' : 'recent';
    $f{page}     = int($get->{page} || 1);
    $f{page}     = 1 if $f{page} < 1 || $f{page} > 500;
    ($f{user}    = lc($get->{user} || '')) =~ s/[^a-z0-9_]//g;
    return %f;
}

sub query_string {
    my ($class, %f) = @_;
    my @q;
    foreach my $k (qw(letter plain maxlen contains sort page)) {
        next unless defined $f{$k} && length $f{$k} && ($k eq 'letter' || $f{$k});
        next if $k eq 'sort' && $f{$k} eq 'recent';
        next if $k eq 'page' && $f{$k} == 1;
        push @q, "$k=" . LJ::eurl($f{$k});
    }
    return @q ? "?" . join("&", @q) : "";
}

sub filter_form {
    my ($class, %f) = @_;

    my $ret = "<form method='GET' action='$LJ::SITEROOT/purged_usernames.bml'>";
    $ret .= "<div class='appwidget-expungeusers-formbar-wrapper pkg'>";
    $ret .= "<div class='appwidget-expungeusers-formbar'>";

    $ret .= "<label>Starts with: " .
        LJ::html_select({ name => 'letter', selected => $f{letter} },
                        '' => 'Any', (map { chr($_) => uc chr($_) } 97..122), '0' => '0-9') .
        "</label> ";
    $ret .= "<label>Length: " .
        LJ::html_select({ name => 'maxlen', selected => $f{maxlen} },
                        0 => 'Any', map { $_ => "$_ or fewer" } @MAXLENS) .
        "</label> ";
    $ret .= "<label>Contains: " .
        LJ::html_text({ name => 'contains', value => $f{contains}, size => 10, maxlength => 15 }) .
        "</label> ";
    $ret .= LJ::html_check({ type => 'checkbox', name => 'plain', id => 'expunged_plain',
                             value => 1, selected => $f{plain} }) .
        "<label for='expunged_plain'> Letters only</label> ";
    $ret .= "<label>Order: " .
        LJ::html_select({ name => 'sort', selected => $f{sort} },
                        recent => 'Most recently freed', az => 'A to Z') .
        "</label> ";
    $ret .= LJ::html_submit(undef, "Show usernames");
    $ret .= "</div>";

    $ret .= "<div class='appwidget-expungeusers-searchuser'>";
    $ret .= LJ::html_text({ name => 'user', value => $f{user}, size => 15, maxlength => 15 });
    $ret .= LJ::html_submit(undef, "Check a username");
    $ret .= "</div>";

    $ret .= "</div></form>";
    return $ret;
}

sub list {
    my ($class, %f) = @_;

    my ($rows, $more) = eval {
        LJ::ExpungedUsers->search(%f, limit => $PAGE_SIZE)
    };
    if ($@) {
        return "<p>That search took too long. Try narrowing it with a starting letter or a shorter length.</p>"
            if $@ =~ /^too slow/;
        die $@;
    }

    my $ret = "<div id='appwidget-expungedusers-random-wrapper'>";
    if (@$rows) {
        $ret .= "<ul id='appwidget-expungedusers-random'>";
        $ret .= "<li>" . LJ::ehtml($_->[0]) . "</li>\n" foreach @$rows;
        $ret .= "</ul>";
    } else {
        $ret .= "<p>No available usernames match those filters.</p>";
    }
    $ret .= "</div>";

    my @nav;
    push @nav, "<a href='$LJ::SITEROOT/purged_usernames.bml" .
               $class->query_string(%f, page => $f{page} - 1) . "'>&lt;&lt; Previous</a>"
        if $f{page} > 1;
    push @nav, "<a href='$LJ::SITEROOT/purged_usernames.bml" .
               $class->query_string(%f, page => $f{page} + 1) . "'>Next &gt;&gt;</a>"
        if $more;
    $ret .= "<p class='appwidget-expungedusers-nav' style='clear: both'>" . join(" | ", @nav) . "</p>"
        if @nav;

    return $ret;
}

sub search_by_user {
    my ($class, $user) = @_;

    my $u = LJ::ExpungedUsers->load_single_user($user);
    my $ret = "<div id='appwidget-expungedusers-search-wrapper'>";
    if ($u) {
        $ret .= "<p><b>" . LJ::ehtml($u->user) . "</b> is available to claim with a rename token.</p>";
    } else {
        my @fuzzy = LJ::ExpungedUsers->fuzzy_load_user($user);
        $ret .= "<p>Sorry, '" . LJ::ehtml($user) . "' is not currently available";
        if (@fuzzy) {
            $ret .= ", but these similar usernames are:</p>";
            $ret .= "<div id='appwidget-expungedusers-fuzzylist-wrapper'><ul>";
            $ret .= "<li>" . LJ::ehtml($_->[0]) . "</li>" foreach @fuzzy;
            $ret .= "</ul></div>";
        } else {
            $ret .= ".</p>";
        }
    }
    $ret .= "</div>";
    return $ret;
}

sub purchase_button {
    my $class = shift;

    my $ret = "<form method='GET' action='$LJ::SITEROOT/pay/' class='purchase-rename-form'>";
    $ret .= LJ::html_hidden('item', 'rename');
    $ret .= LJ::html_submit(undef, 'Purchase a Rename Token');
    $ret .= "</form>";

    return $ret;
}

1;
