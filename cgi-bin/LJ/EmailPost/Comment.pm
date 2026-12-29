package LJ::EmailPost::Comment;

# Reply-to-comment-via-email: outbound notification emails carry a
# per-comment Reply-To address; the inbound worker validates it and
# posts the reply via the normal comment-post path.
#
# Wire format (the signed <tstamp> field bounds token lifetime):
#   <userid>-<journalid>-<ditemid>-<dtalkid>-<tstamp>-<sig>@$LJ::EMAIL_REPLY_DOMAIN
# where tstamp = unix mint time and
#   sig = sha256_hex(join(":", "ecreply", $journalid, $ditemid, $dtalkid,
#                                $tstamp, $u->emailpost_auth))
#
# tstamp is inside the signed payload, so it can't be altered to extend the
# token's life; the inbound worker rejects tokens older than
# $LJ::EMAIL_REPLY_TTL (default 30 days).
#
# `emailpost_auth` is a per-user random userprop — not password-derived,
# so notification tokens leak no password material.

use strict;
use warnings;
use LJ::Auth;

use Digest::SHA;
use Mail::Address ();
# talklib.pl::mail_comments uses MIME::Lite without `use`ing it
# (relies on ljmail.pl pulling it in Apache mod_perl context). Worker
# context doesn't load ljmail.pl, so load MIME::Lite explicitly.
use MIME::Lite ();

require "$ENV{LJHOME}/cgi-bin/ljlib.pl";

# ---------------------------------------------------------------------------
# Outbound: per-comment Reply-To address generation
# ---------------------------------------------------------------------------

# Returns the bare reply-to address (no display-name framing).
#   LJ::EmailPost::Comment->replyto_address($recipient_u, $journalu, $ditemid, $dtalkid)
sub replyto_address {
    my ( $class, $u, $journalu, $ditemid, $dtalkid ) = @_;
    return undef unless LJ::isu($u) && LJ::isu($journalu);

    my $domain = $LJ::EMAIL_REPLY_DOMAIN
        or return undef;    # not configured -> skip Reply-To header

    # mint the issuance time into the token so replies past the TTL
    # (leaked/forwarded notification Reply-To addresses) stop validating.
    my $tstamp = time();
    return join( "-",
        $u->{userid}, $journalu->{userid},
        $ditemid + 0, $dtalkid + 0, $tstamp,
        $class->_hash( $u, $journalu, $ditemid, $dtalkid, $tstamp ),
    ) . '@' . $domain;
}

# Returns a Reply-To header value with a display-name prefix
# ("user_being_replied_to <user-journal-...@reply.insanejournal.com>"),
# suitable for stuffing into a notification email's Reply-To field.
sub replyto_address_header {
    my ( $class, $u, $journalu, $ditemid, $dtalkid ) = @_;
    my $addr = $class->replyto_address( $u, $journalu, $ditemid, $dtalkid )
        or return undef;
    my $name = $u->user . ' (reply via email)';
    $name =~ s/[\n\r"<>]//g;
    return qq{"$name" <$addr>};
}

# ---------------------------------------------------------------------------
# Inbound: dispatch + processing
# ---------------------------------------------------------------------------

# Every domain a reply may be addressed to: the one this instance mints
# plus @LJ::EMAIL_REPLY_DOMAIN_ALIASES. There is one inbound mail host
# for every site sharing the database, but each site mints Reply-To
# addresses under its own domain, so the inbound side has to recognise
# all of them. The domain is not part of the signed token, so a reply
# to any accepted domain validates against the same user secret.
sub accepted_domains {
    my %seen;
    return grep { length $_ && !$seen{ lc $_ }++ }
        $LJ::EMAIL_REPLY_DOMAIN, @LJ::EMAIL_REPLY_DOMAIN_ALIASES;
}

# Given a MIME::Entity, return the parsed reply-token
# (the left-hand side of our reply-to address) if present in the
# To: header. Returns undef if the email isn't for us.
sub find_destination {
    my ( $class, $mime_entity ) = @_;
    return undef unless $LJ::EMAIL_REPLY_DOMAIN;

    my @domains = $class->accepted_domains;
    my @addrs = Mail::Address->parse( $mime_entity->head->get('To') );
    foreach my $a (@addrs) {
        my $email = $a->address;
        foreach my $domain (@domains) {
            if ( $email =~ /^(\S+?)\@\Q$domain\E$/i ) {
                return $1;
            }
        }
    }
    return undef;
}

# True if this MIME::Entity is one we want to handle.
sub should_handle {
    my ( $class, $mime_entity ) = @_;
    return $class->find_destination($mime_entity) ? 1 : 0;
}

# Main entry point. Returns ($success, $msg) where $success is 1
# on completed-and-posted, 0 on permanent-fail (don't retry).
# Caller is the inbound-email worker.
sub process {
    my ( $class, $mime_entity ) = @_;

    my $token = $class->find_destination($mime_entity)
        or return ( 0, "Not addressed to a reply-domain address." );

    my $self = bless { _entity => $mime_entity }, $class;

    my $err = $self->_parse_destination($token);
    return ( 0, $err ) if $err;

    $err = $self->_check_sender;
    return ( 0, $err ) if $err;

    return $self->_post_comment;
}

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

# Parses the left-hand-side token and validates the embedded sig.
# On success populates $self->{u, ju, ditemid, dtalkid}; returns
# undef. On failure returns an error string.
sub _parse_destination {
    my ( $self, $token ) = @_;

    my ( $userid, $journalid, $ditemid, $dtalkid, $tstamp, $sig ) =
        split /-/, $token, 6;
    return "Malformed reply token"
        unless defined $userid
        && defined $journalid
        && defined $ditemid
        && defined $dtalkid
        && defined $tstamp
        && defined $sig;

    # reject tokens older than the TTL (or bearing a future timestamp).
    # A leaked/forwarded notification Reply-To is otherwise replayable forever.
    # Mirrors ecphash's TTL enforcement. (Tokens minted before this deploy have
    # only 5 fields, so $sig lands undef -> "Malformed reply token" -> they stop
    # working; they would have aged out under the TTL anyway.)
    my $ttl = $LJ::EMAIL_REPLY_TTL || ( 30 * 86400 );
    my $now = time();
    # 300s of future grace: minting (web/notification host) and verification
    # (inbound-email worker) can run on different hosts with slight clock skew.
    return "Reply token expired"
        if $tstamp !~ /^\d+$/
        || $tstamp > $now + 300
        || ( $now - $tstamp ) > $ttl;

    my $u  = LJ::load_userid($userid)  or return "Unknown user.";
    my $ju = LJ::load_userid($journalid) or return "Unknown journal.";

    my $expected = ref($self)->_hash( $u, $ju, $ditemid, $dtalkid, $tstamp );
    return "Invalid reply auth"
        unless LJ::Auth::_ct_eq( $sig, $expected );

    $self->{u}       = $u;
    $self->{ju}      = $ju;
    $self->{ditemid} = $ditemid + 0;
    $self->{dtalkid} = $dtalkid + 0;
    return undef;
}

# Verifies From: against the user's email or their emailpost_allowfrom
# userprop (shared with the post-by-email feature).
#
# KNOWN LIMITATION: this trusts the From: header at face value, which
# a sufficiently-motivated attacker can forge. The mitigation requires
# DKIM+SPF gating at the MTA layer (running an OpenDKIM/OpenDMARC
# milter in postfix and rejecting mail without aligned authenticated
# domains), then reading `Authentication-Results` here to confirm the
# domain in the From: actually authenticated. Not blocked on any
# current incident; just kept here so the threat model is documented
# next time someone touches this path.
sub _check_sender {
    my ($self) = @_;

    my $u = $self->{u};
    my @from = Mail::Address->parse( $self->{_entity}->head->get('From') );
    return "Missing From: header" unless @from;
    my $from = lc $from[0]->address;

    # The user's own validated address, plus anything in their
    # emailpost_allowfrom list (shared with post-by-email). Compared
    # through the same subaddress-tolerant matcher post-by-email uses.
    require "$ENV{LJHOME}/cgi-bin/ljemailgateway-web.pl"
        unless LJ::Emailpost->can('sender_matches');
    my $allowfrom = $u->prop('emailpost_allowfrom') // '';
    my @allowed = ( ( $u->email_raw || () ), split /\s*,\s*/, $allowfrom );
    # get_errors flags ride along in the stored list: addr(E)
    s/\(.*\)$// for @allowed;
    return undef if LJ::Emailpost::sender_matches( $from, @allowed );

    return "Sender address $from not authorized for $u->{user}";
}

# Strip quoted-reply cruft + headers from the body, post the comment
# via the addcomment protocol.
sub _post_comment {
    my ($self) = @_;

    # Pull a text body out of the MIME tree. Prefer text/plain; fall
    # back to text/html stripped to text.
    my $body = _extract_text_body( $self->{_entity} );
    return ( 0, "No usable text body" )
        unless defined $body && length $body;

    # Trim quoted-reply cruft. Conservative: drop everything from
    # the first "On <date>, <user> wrote:" line down. This is the
    # form most clients (Gmail, Apple Mail, Outlook) use.
    $body =~ s/\n+On .{1,200}wrote:.*\z//s;
    $body =~ s/\n+--+\s*\n.*\z//s;    # email signature
    $body =~ s/^\s+//;
    $body =~ s/\s+\z//;

    return ( 0, "Reply body is empty after cleanup" )
        unless length $body;

    # MIME decoding leaves $body utf8-flagged; the shared comment
    # pipeline expects octets (the web path submits octets), and its
    # byte-oriented consumers (memcache gzip, MD5) die on wide
    # characters -- fatally under mailgated, and only after
    # enter_comment has written the DB row but before the duplicate
    # marker is set, so the same email re-posts on every sweep.
    # Encode once here so this path hands over exactly what the web
    # path would.
    utf8::encode($body) if utf8::is_utf8($body);

    require "$ENV{LJHOME}/cgi-bin/talklib.pl";

    my $journalu = $self->{ju};
    my $jitemid  = $self->{ditemid} >> 8;    # ditemid = jitemid*256 + anum
    my $item     = LJ::Talk::get_journal_item( $journalu, $jitemid );
    return ( 0, "Entry not found (journalid="
        . $journalu->{userid} . " jitemid=$jitemid)", 'permanent' )
        unless $item;

    # Preflight the deterministic permanent-failure cases so the
    # operator sees an authoritative log line instead of the generic
    # "post_comment failed: <fuzzy>" that the downstream classifier
    # has to guess at. post_comment itself still enforces these; we
    # just bail earlier with a clearer message.
    return ( 0, "Entry $jitemid in $journalu->{user} has comments disabled", 'permanent' )
        if ref $item->{props} && $item->{props}{opt_nocomments};
    return ( 0, "Journal $journalu->{user} statusvis=$journalu->{statusvis}", 'permanent' )
        if $journalu->{statusvis} && $journalu->{statusvis} =~ /^[DSX]$/;

    # dtalkid=0 means top-level reply to the entry; else child of that comment.
    my $parent;
    if ( $self->{dtalkid} ) {
        my $jptalkid = $self->{dtalkid} >> 8;
        my $row = $journalu->selectrow_hashref(
            "SELECT jtalkid, parenttalkid, posterid, datepost, state, "
                . "nodetype, nodeid FROM talk2 "
                . "WHERE journalid=? AND jtalkid=?",
            undef, $journalu->{userid}, $jptalkid,
        );
        $parent = {
            talkid       => $row->{jtalkid},
            state        => $row->{state},
            posterid     => $row->{posterid},
            parenttalkid => $row->{parenttalkid},
        } if $row;
    }
    $parent ||= { talkid => 0, state => '' };

    my $entryu = LJ::load_userid( $item->{posterid} );
    my $up     = $self->{u};

    # Bans. The web path enforces these in LJ::Talk::Post::init, which this
    # path bypasses entirely by calling post_comment directly -- and
    # post_comment does not check bans itself. Without these two checks a
    # banned user can just reply by email and land the comment anyway.
    # Both the journal owner's ban and the entry author's ban apply; see the
    # matching pair in talklib.pl.
    # log_ban_block writes to statushistory rather than warn()ing on purpose:
    # mailgated turns warnings into fatals, so a warn here would kill the
    # message instead of recording it (see the 2026-05-28 wide-char incident).
    if ( $up && LJ::is_banned( $up, $journalu ) ) {
        LJ::Talk::Post::log_ban_block( $up, $journalu, 'journal owner (email)',
            $self->{ditemid} );
        return ( 0, "Poster $up->{user} is banned from $journalu->{user}",
            'permanent' );
    }
    if (   $up
        && $entryu
        && !LJ::u_equals( $entryu, $journalu )
        && LJ::is_banned( $up, $entryu ) )
    {
        LJ::Talk::Post::log_ban_block( $up, $entryu, 'entry author (email)',
            $self->{ditemid} );
        return ( 0,
            "Poster $up->{user} is banned by entry author $entryu->{user}",
            'permanent' );
    }

    # ...and the parent commenter's ban, mirroring the web path's check and
    # its exemptions: no effect when the parent's poster is the replier, the
    # journal owner, or the entry author (covered above), nor when the
    # replier runs the space (can_manage: owner or asylum maintainer).  the
    # entry's author is deliberately not exempt -- see the web check.
    if (   $up
        && $parent->{posterid}
        && !LJ::can_manage( $up, $journalu ) )
    {
        my $paru = LJ::load_userid( $parent->{posterid} );
        if (   $paru
            && !LJ::u_equals( $paru, $up )
            && !LJ::u_equals( $paru, $journalu )
            && !LJ::u_equals( $paru, $entryu )
            && LJ::is_banned( $up, $paru ) )
        {
            LJ::Talk::Post::log_ban_block( $up, $paru,
                'parent commenter (email)', $self->{ditemid} );
            return ( 0,
                "Poster $up->{user} is banned by parent commenter $paru->{user}",
                'permanent' );
        }
    }

    # derive the initial comment state from the journal's screening
    # settings (mirror LJ::Talk::Post::init in talklib.pl). Hardcoding 'A' let
    # email replies bypass journal comment screening entirely. $up is always
    # defined here (email replies are authenticated as a user), so the
    # anonymous-screen (R) branch is moot but kept for parity with the web path.
    my $state     = 'A';
    my $screening = LJ::Talk::screening_level( $journalu, $jitemid ) // '';
    if (   $screening eq 'A'
        || ( $screening eq 'R' && !$up )
        || ( $screening eq 'F' && !( $up && LJ::is_friend( $journalu, $up ) ) ) )
    {
        $state = 'S';
    }
    $state = 'A'
        if LJ::Talk::can_unscreen( $up, $journalu, $entryu, $entryu->{user} );

    my $comment = {
        u               => $self->{u},
        body            => $body,
        subject         => '',
        state           => $state,
        preformat       => 0,
        picture_keyword => undef,
        usertype        => 'user',
        subjecticon     => 'none',
    };

    my $err;
    my $rv = LJ::Talk::Post::post_comment(
        $entryu, $journalu,
        $comment, $parent, $item, \$err,
    );

    unless ($rv) {
        # Classify the failure. DB / lock / connection-loss errors
        # are TRANSIENT — caller should route to retry, not permanent
        # dequeue. Everything else (validation, spam reject, missing
        # parent, etc.) is permanent.
        my $msg = $err // 'unknown';
        my $transient =
            $msg =~ /\b(db|database|connection|2002|2003|2006|2013|deadlock|lock\s*wait|timeout|busy)\b/i
         || $msg =~ /\bDBI\b/i
         || $msg =~ /\bcan'?t\s+connect\b/i;
        return ( 0, "post_comment failed: $msg", $transient ? 'retry' : 'permanent' );
    }

    my $dtalkid = $comment->{talkid} * 256 + ( $item->{anum} || 0 );
    return ( 1, "Email reply posted as dtalkid=$dtalkid" );
}

# Extract a text body from the MIME tree.
#
# For multipart/alternative we prefer the text/html part over text/plain.
# Counter-intuitive, but deliberate: many clients (notably Gmail) emit a
# text/plain alternative that is cosmetically hard-wrapped at ~78 columns.
# Those wrap newlines are indistinguishable from intentional breaks once
# in plain text, and the comment is posted with preformat=0 (newline ->
# <br>), so every wrap point becomes a <br> and paragraphs shatter
# mid-sentence. The text/html part carries the message's true block
# structure with no cosmetic wrapping, so flattening it to text yields the
# breaks the sender actually intended. text/plain is the fallback (with
# RFC 3676 format=flowed unwrapping for clients that send it).
sub _extract_text_body {
    my ($entity) = @_;
    return undef unless ref $entity;

    if ( $entity->is_multipart ) {
        # Prefer html > plain > anything else (incl. nested multiparts).
        my ( @html, @plain, @other );
        foreach my $part ( $entity->parts ) {
            my $t = lc( $part->mime_type || '' );
            if    ( $t eq 'text/html' )  { push @html,  $part; }
            elsif ( $t eq 'text/plain' ) { push @plain, $part; }
            else                         { push @other, $part; }
        }
        foreach my $part ( @html, @plain, @other ) {
            my $body = _extract_text_body($part);
            return $body if defined $body && length $body;
        }
        return undef;
    }

    my $type = $entity->mime_type || '';
    if ( $type eq 'text/plain' ) {
        my $text = _decode_body($entity);
        return undef unless defined $text;
        # RFC 3676 format=flowed: rejoin soft-wrapped lines (those ending
        # in a space) so wrapped paragraphs aren't broken into <br>s.
        if ( lc( $entity->head->mime_attr('content-type.format') // '' ) eq 'flowed' ) {
            my $delsp =
                lc( $entity->head->mime_attr('content-type.delsp') // '' ) eq 'yes';
            $text = _unwrap_flowed( $text, $delsp );
        }
        return $text;
    }
    if ( $type eq 'text/html' ) {
        return _html_to_text( _decode_body($entity) // '' );
    }
    return undef;
}

# Flatten HTML to text, turning real block boundaries into newlines but
# NOT inventing breaks where the HTML merely flows (HTML source carries no
# cosmetic line wrapping). Tags are stripped; comment-HTML safety is
# enforced downstream by the comment cleaner. W3.6 tracks switching the
# entity decode to HTML::Entities for fuller coverage.
sub _html_to_text {
    my ($html) = @_;
    return '' unless defined $html;

    $html =~ s{<(script|style)\b[^>]*>.*?</\1>}{}gis;   # never want as text

    # Explicit breaks and common block-element boundaries -> newline.
    # Gmail wraps each visual line in a <div> and paragraphs in <p>; an
    # unbroken paragraph is a single block, so this keeps intended breaks
    # without manufacturing wrap breaks.
    $html =~ s{<br\s*/?>}{\n}gi;
    $html =~ s{</(?:p|div|li|tr|h[1-6]|blockquote)>}{\n}gi;
    $html =~ s{<(?:p|div|li|tr|h[1-6]|blockquote)\b[^>]*>}{\n}gi;

    $html =~ s{<[^>]+>}{}g;       # strip remaining tags

    $html =~ s{&nbsp;}{ }gi;
    $html =~ s{&amp;}{&}gi;
    $html =~ s{&lt;}{<}gi;
    $html =~ s{&gt;}{>}gi;
    $html =~ s{&quot;}{"}gi;
    $html =~ s{&#39;|&apos;}{'}gi;

    $html =~ s{[ \t]+\n}{\n}g;     # trim trailing space on lines
    $html =~ s{\n{3,}}{\n\n}g;     # collapse block-open/close blank runs

    return $html;
}

# RFC 3676 format=flowed unwrapping. A line ending in a space is a soft
# (flowed) break that continues onto the next line; a line without one is
# a hard break. Honors delsp and leading-space "stuffing"; leaves the
# "-- " signature separator intact.
sub _unwrap_flowed {
    my ( $text, $delsp ) = @_;
    my @out;
    my $accum;
    foreach my $line ( split /\r?\n/, $text, -1 ) {
        $line =~ s/^ //;                              # un-stuff one leading space
        if ( $line ne '-- ' && $line =~ / $/ ) {      # soft (flowed) line
            $line =~ s/ $// if $delsp;                # delsp drops the break space
            $accum = defined $accum ? $accum . $line : $line;
        }
        else {                                        # hard line ends the run
            if ( defined $accum ) { push @out, $accum . $line; $accum = undef; }
            else                  { push @out, $line; }
        }
    }
    push @out, $accum if defined $accum;
    return join( "\n", @out );
}

sub _decode_body {
    my ($entity) = @_;
    my $body = eval { $entity->bodyhandle && $entity->bodyhandle->as_string };
    return undef unless defined $body && length $body;
    eval { utf8::decode($body); };
    return $body;
}

# Token sig is keyed by per-user emailpost_auth so a site-secret
# leak doesn't unmask all reply tokens.
sub _hash {
    my ( $class, $u, $ju, $ditemid, $dtalkid, $tstamp ) = @_;
    my $secret = $u->emailpost_auth
        or die "No emailpost_auth for user $u->{user}";
    # bind the issuance timestamp into the signed payload so the wire
    # token's -<tstamp>- field can't be altered to dodge the TTL check.
    return Digest::SHA::sha256_hex(
        join( ':', 'ecreply', $ju->{userid}, $ditemid + 0, $dtalkid + 0,
              $tstamp + 0, $secret )
    );
}

# --- Userprop accessors injected onto LJ::User ---
*LJ::User::emailpost_auth          = \&_user_emailpost_auth;
*LJ::User::generate_emailpost_auth = \&_user_generate_emailpost_auth;

sub _user_emailpost_auth {
    my ($u) = @_;
    return $u->prop('emailpost_auth') || _user_generate_emailpost_auth($u);
}

sub _user_generate_emailpost_auth {
    my ($u) = @_;
    my $auth = LJ::rand_chars(40);
    $u->set_prop( emailpost_auth => $auth );
    return $auth;
}

1;
