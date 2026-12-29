package LJ::MasterAccount::Switch;
use strict;

use LJ::MasterAccount;
use LJ::MasterAccount::Login;

# Switching from a keyring into one of its journals.
#
# The whole design rests on one property: a switched-in session is not
# equivalent to a login session, it IS one. So this calls the same
# make_login_session that htdocs/login.bml calls, and deliberately does not
# reimplement any part of it.
#
# That matters beyond tidiness. make_login_session does more than mint a row:
# it sets remote, writes the uniq->account mapping the abuse tooling correlates
# on, runs login_add_opts and post_login hooks, restores language and scheme,
# and marks the account active. A hand-rolled version that skipped the uniq
# mapping would quietly make every switched-into journal invisible to ban
# evasion tracking -- which is the kind of regression nobody notices until it
# matters.

# The gates login.bml applies before it mints a session, in the same order.
#
# Taken from that page rather than from memory: it refuses a locked account and
# a read-only database, and requires TOS agreement -- but it does NOT refuse a
# suspended account, which can log in today. Copying a gate set is how the copy
# drifts, so the ones that differ are called out rather than assumed.
#
# Returns (1) or (0, reason).
sub may_switch {
    my (undef, $u) = @_;
    return (0, 'nouser') unless $u;

    return (0, 'expunged')  if $u->is_expunged;
    return (0, 'nocluster') unless $u->{clusterid};

    # login.bml refuses this outright rather than showing an error in the form
    return (0, 'readonly')  if LJ::get_cap($u, "readonly");
    return (0, 'locked')    if $u->{statusvis} eq 'L';

    # Switch-only, and not inherited from login.bml, which permits it. A
    # suspended journal can still be logged into directly with its password;
    # what it should not get is a frictionless door from a keyring. Stated here
    # rather than folded into the shared set so the difference is deliberate.
    return (0, 'suspended') if $u->{statusvis} eq 'S';

    LJ::load_user_props($u, "legal_tosagree");
    return (0, 'tos') unless $u->tosagree_verify;

    return (1);
}

# Perform the switch. Returns (1) or (0, reason).
sub switch_to {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;

    my $sess = $args{session} or return (0, 'nosession');
    my $u    = $args{u}       or return (0, 'nouser');

    # The journal must be on this keyring. Reading the link fresh rather than
    # trusting a list the caller assembled: this is the authorisation check.
    my $links = LJ::MasterAccount->links($sess->{masterid});
    return (0, 'notlinked') unless grep { $_ == $u->userid } @$links;

    my ($may, $why) = LJ::MasterAccount::Switch->may_switch($u);
    return (0, $why) unless $may;

    # The one call that matters. Not LJ::Session->create, not a copy of what it
    # does -- the same entry point login.bml uses, so the resulting session is
    # indistinguishable from one made by typing the password.
    $u->make_login_session($args{exptype} || 'short', $args{bindip} || '');

    LJ::MasterAccount::Login->log_event(
        masterid => $sess->{masterid}, userid => $u->userid, action => 'switch',
        actorid => $sess->{masterid}, actortype => 'S', sessid => $sess->{sessid});

    return (1);
}

# The option value the switcher uses for "no journal". Not a username: '*'
# cannot appear in one, and it is compared for exact equality before any
# canonicalisation, so nothing a user could register can collide with it.
our $SIGNED_OUT = '*signout*';

# Sign out of the journal without signing out of the keyring.
#
# Destroys the session rather than dropping the cookie. Journal subdomains
# hold their own per-domain cookies, validated against the session row, so
# removing the row is what makes this every journal rather than only the one
# whose cookie this origin can see. The keyring session is a separate cookie
# and is untouched.
sub sign_out_journal {
    my (undef, %args) = @_;
    return (0, 'disabled') unless LJ::MasterAccount->enabled;
    my $sess = $args{session} or return (0, 'nosession');

    my $remote = LJ::get_remote();
    return (1, undef) unless $remote;   # already nobody; nothing to undo

    require LJ::MasterAccount::Login;
    LJ::MasterAccount::Login->log_event(
        masterid  => $sess->{masterid},
        userid    => $remote->id,
        action    => 'journal_signout',
        actorid   => $sess->{masterid},
        actortype => 'S',
        sessid    => $sess->{sessid},
    );
    $remote->logout;
    return (1, undef);
}

# Where to send them afterwards.
#
# The destination arrives from a page the keyring does not control -- on a
# journal subdomain it is rendered into markup the journal's owner wrote -- so
# it is validated against an allowlist and never simply trusted.
#
# Anything that fails falls back to the keyring rather than erroring: a bad
# return URL is not worth failing an otherwise good switch over.
sub validate_return {
    my (undef, $ret) = @_;
    my $fallback = "$LJ::MASTER_SITEROOT/keyring/index.bml";
    return $fallback unless defined $ret && length $ret;

    # Rejected before the host is even extracted: protocol-relative URLs and
    # userinfo tricks both aim at making a parser disagree with a browser about
    # which host it is looking at.
    return $fallback if $ret =~ m!^//!;
    return $fallback if $ret =~ m!\@!;
    return $fallback unless $ret =~ m!^https://([^/?\#]+)(/.*)?$!;

    my $host = lc $1;
    $host =~ s/:\d+$//;

    # a journal subdomain
    my $domain = lc $LJ::USER_DOMAIN;
    return $ret if $host =~ /^[\w-]+\.\Q$domain\E$/;

    # the site itself, or the keyring origin
    return $ret if $host eq lc $LJ::DOMAIN_WEB;
    return $ret if $host eq lc $LJ::DOMAIN;
    return $ret if $LJ::MASTER_DOMAIN && $host eq lc $LJ::MASTER_DOMAIN;

    return $fallback;
}

1;
