#!/usr/bin/perl
#

use strict;
no warnings 'uninitialized';

package LJ;

# <LJFUNC>
# name: LJ::sysban_check
# des: Given a 'what' and 'value', checks to see if a ban exists
# args: what, value
# des-what: The ban type
# des-value: The value which triggers the ban
# returns: 1 if a ban exists, 0 otherwise
# </LJFUNC>
sub sysban_check {
    my ($what, $value) = @_;

    # cache if ip ban
    if ($what eq 'ip') {

        my $now = time();
        my $ip_ban_delay = $LJ::SYSBAN_IP_REFRESH || 120; 

        # check memcache first if not loaded
        unless ($LJ::IP_BANNED_LOADED + $ip_ban_delay > $now) {
            my $memval = LJ::MemCache::get("sysban:ip");
            if ($memval) {
                *LJ::IP_BANNED = $memval;
                $LJ::IP_BANNED_LOADED = $now;
            } else {
                $LJ::IP_BANNED_LOADED = 0;
            }
        }
        
        # is it already cached in memory?
        if ($LJ::IP_BANNED_LOADED) {
            return LJ::_sysban_ip_hit($value);
        }

        my $dbh = LJ::get_db_writer();
        return undef unless $dbh;

        # build cache from db
        %LJ::IP_BANNED = ();
        my $sth = $dbh->prepare("SELECT value, UNIX_TIMESTAMP(banuntil) FROM sysban " .
                                "WHERE status='active' AND what='ip' " .
                                "AND NOW() > bandate " .
                                "AND (NOW() < banuntil OR banuntil IS NULL)");
        $sth->execute;
        return undef if $dbh->err;
        while (my ($val, $exp) = $sth->fetchrow_array) {
            $LJ::IP_BANNED{$val} = $exp || 0;
        }

        # set in memcache
        LJ::MemCache::set("sysban:ip", \%LJ::IP_BANNED, $ip_ban_delay);
        $LJ::IP_BANNED_LOADED = time();

        # return value to user
        return LJ::_sysban_ip_hit($value);
    }

    # cache if uniq ban
    if ($what eq 'uniq') {

        # check memcache first if not loaded
        unless ($LJ::UNIQ_BANNED_LOADED) {
            my $memval = LJ::MemCache::get("sysban:uniq");
            if ($memval) {
                *LJ::UNIQ_BANNED = $memval;
                $LJ::UNIQ_BANNED_LOADED++;
            }
        }

        # is it already cached in memory?
        if ($LJ::UNIQ_BANNED_LOADED) {
            return (defined $LJ::UNIQ_BANNED{$value} &&
                    ($LJ::UNIQ_BANNED{$value} == 0 ||     # forever
                     $LJ::UNIQ_BANNED{$value} > time())); # not-expired
        }

        my $dbh = LJ::get_db_writer();
        return undef unless $dbh;

        # set this now before the query
        $LJ::UNIQ_BANNED_LOADED++;

        # build cache from db
        %LJ::UNIQ_BANNED = ();
        my $sth = $dbh->prepare("SELECT value, UNIX_TIMESTAMP(banuntil) FROM sysban " .
                                "WHERE status='active' AND what='uniq' " .
                                "AND NOW() > bandate " .
                                "AND (NOW() < banuntil OR banuntil IS NULL)");
        $sth->execute();
        return undef $LJ::UNIQ_BANNED_LOADED if $sth->err;
        while (my ($val, $exp) = $sth->fetchrow_array) {
            $LJ::UNIQ_BANNED{$val} = $exp || 0;
        }

        # set in memcache
        my $exp = 60*15; # 15 minutes
        LJ::MemCache::set("sysban:uniq", \%LJ::UNIQ_BANNED, $exp);

        # return value to user
        return $LJ::UNIQ_BANNED{$value};
    }

    # need the db below here
    my $dbh = LJ::get_db_writer();
    return undef unless $dbh;

    # standard check helper
    my $check = sub {
        my ($wh, $vl) = @_;

        return $dbh->selectrow_array(qq{
                SELECT COUNT(*)
                FROM sysban
                WHERE status = 'active'
                  AND what = ?
                  AND value = ?
                  AND NOW() > bandate
                  AND (NOW() < banuntil
                       OR banuntil = 0
                       OR banuntil IS NULL)
            }, undef, $wh, $vl);
    };

    # check both ban by email and ban by domain if we have an email address
    if ($what eq 'email') {
        # short out if this email really is banned directly, or if we can't parse it
        return 1 if $check->('email', $value);
        return 0 unless $value =~ /@(.+)$/;

        # see if this domain is banned
        my @domains = split(/\./, $1);
        return 0 unless scalar @domains >= 2;
        return 1 if $check->('email_domain', "$domains[-2].$domains[-1]");

        # must not be banned
        return 0;
    }

    # talk_ip_test holds an IP value but is checked here rather than
    # through the cached 'ip' path above. Its bans are normalized to the /64 on
    # create (LJ::sysban_create), so a v6 client has to be matched at the /64
    # too -- otherwise the stored ban could never fire.
    if ($what eq 'talk_ip_test' && LJ::ip_is_v6($value)) {
        return 1 if $check->($what, $value);          # legacy /128 rows
        my $prefix = LJ::ip_v6_prefix64($value);
        return $prefix ? $check->($what, $prefix) : 0;
    }

    # non-ip bans come straight from the db
    return $check->($what, $value);
}

# is $uri the bot-policy page, and therefore exempt from ban enforcement?
#
# The three request-level ban gates (uniq in LJ::UniqCookie->sysban_should_block,
# ip and the forbid_request/@LJ::BAN_UA hook in Apache::LiveJournal) each guarded
# themselves with a bare:
#
#     ... && index($uri, $LJ::BLOCKED_BOT_URI) != 0
#
# whose intent is "enforce, unless the client is asking for the bot-policy page".
# But $LJ::BLOCKED_BOT_URI has never been set on this install — not in
# ljdefaults.pl, not in cgi-bin/ljconfig.pl, and not in either EFS config. Perl
# treats the undef needle as the empty string, index($uri, "") returns 0, so the
# guard evaluated 0 != 0 = false and short-circuited EVERY enforcement path.
# Result: uniq bans, IP bans and @LJ::BAN_UA have all been silent no-ops in
# production, while still recording rows and looking applied in the admin UI.
#
# Fail CLOSED: with no policy page configured there is nothing to exempt, so
# enforce. Only an explicitly configured, non-empty prefix exempts anything.
sub sysban_bot_uri_exempt {
    my $uri = shift;

    return 0 unless defined $LJ::BLOCKED_BOT_URI && length $LJ::BLOCKED_BOT_URI;
    return index($uri, $LJ::BLOCKED_BOT_URI) == 0 ? 1 : 0;
}

# does this client IP hit an active entry in %LJ::IP_BANNED?
#
# The ban table is an exact-keyed hash, so an IPv6 ban has to be matched at the
# same granularity it is stored. Bans are normalized to the /64 on create
# (LJ::ip_ban_normalize), so for a v6 client we check the exact address first
# (legacy /128 rows) and then its /64.
#
# Also unifies the expiry test: the pre-existing DB-populating path returned the
# raw hash value, so a never-expiring ban (stored as 0) read as falsy and did
# not register on the request that rebuilt the cache. Both paths now use this.
sub _sysban_ip_hit {
    my $ip = shift;

    my $active = sub {
        my $key = shift;
        return 0 unless defined $key && defined $LJ::IP_BANNED{$key};
        return ($LJ::IP_BANNED{$key} == 0 ||        # forever
                $LJ::IP_BANNED{$key} > time()) ? 1 : 0;
    };

    return 1 if $active->($ip);
    return 1 if LJ::ip_is_v6($ip) && $active->(LJ::ip_v6_prefix64($ip));
    return 0;
}

# <LJFUNC>
# name: LJ::sysban_note
# des: Inserts a properly-formatted row into statushistory noting that a ban has been triggered
# args: userid?, notes, vars
# des-userid: The userid which triggered the ban, if available
# des-notes: A very brief description of what triggered the ban
# des-vars: A hashref of helpful variables to log, keys being variable name and values being values
# returns: nothing
# </LJFUNC>
sub sysban_note
{
    my ($userid, $notes, $vars) = @_;

    $notes .= ":";
    map { $notes .= " $_=$vars->{$_};" if $vars->{$_} } sort keys %$vars;
    LJ::statushistory_add($userid, 0, 'sysban_trig', $notes);

    return;
}

# <LJFUNC>
# name: LJ::sysban_block
# des: Notes a sysban in statushistory and returns a fake http error message to the user
# args: userid?, notes, vars
# des-userid: The userid which triggered the ban, if available
# des-notes: A very brief description of what triggered the ban
# des-vars: A hashref of helpful variables to log, keys being variable name and values being values
# returns: nothing
# </LJFUNC>
sub sysban_block
{
    my ($userid, $notes, $vars) = @_;

    LJ::sysban_note($userid, $notes, $vars);

    my $msg = <<'EOM';
<html>
<head>
<title>503 Service Unavailable</title>
</head>
<body>
<h1>503 Service Unavailable</h1>
The service you have requested is temporarily unavailable.
</body>
</html>
EOM

    # may not run from web context (e.g. mailgated.pl -> supportlib -> ..)
    eval { BML::http_response(200, $msg); };

    return;
}

# <LJFUNC>
# name: LJ::sysban_create
# des: creates a sysban
# args: hash of what, value, bandays, note
# des-what: the criteria we're sysbanning on
# des-value: the value we're banning
# des-bandays: length of sysban (0 for forever)
# des-note: note to go with the ban (optional)
# returns: 1 on success, 0 on failure
# </LJFUNC>
sub sysban_create {
    my %opts = @_;

    my $dbh = LJ::get_db_writer();

    my $banuntil = "NULL";
    if ($opts{'bandays'}) {
        $banuntil = "NOW() + INTERVAL " . $dbh->quote($opts{'bandays'}) . " DAY";
    }

    # strip out leading/trailing whitespace
    $opts{'value'} = LJ::trim($opts{'value'});

    # store IP bans in the form sysban_check can actually match --
    # IPv6 collapses to its /64. Leaves IPv4 untouched. Only rewrites when
    # normalization succeeds, so a malformed value still reaches validation /
    # the DB unchanged rather than being silently dropped.
    #
    # no_ip_widen: for UNATTENDED, remotely-triggerable ban paths (lostinfo.bml
    # auto-bans an IP when a banned uniq shows up). Widening those to a /64
    # would let one banned visitor on a shared LAN 503 every device around them
    # for a day, with no operator in the loop. Those stay at the single address.
    if (($opts{'what'} eq 'ip' || $opts{'what'} eq 'talk_ip_test')
        && !$opts{'no_ip_widen'}) {
        my $norm = LJ::ip_ban_normalize($opts{'value'});
        $opts{'value'} = $norm if defined $norm;
    }

    # do insert
    $dbh->do("INSERT INTO sysban (what, value, note, bandate, banuntil) VALUES (?, ?, ?, NOW(), $banuntil)",
             undef, $opts{'what'}, $opts{'value'}, $opts{'note'});
    return $dbh->errstr if $dbh->err;
    my $banid = $dbh->{'mysql_insertid'};

    my $exptime = time() + 86400*$opts{bandays};
    # special case: creating ip/uniq ban
    if ($opts{'what'} eq 'ip') {
        LJ::procnotify_add("ban_ip", { 'ip' => $opts{'value'}, exptime => $exptime });
        LJ::MemCache::delete("sysban:ip");
    }

    if ($opts{'what'} eq 'uniq') {
        LJ::procnotify_add("ban_uniq", { 'uniq' => $opts{'value'}, exptime => $exptime});
        LJ::MemCache::delete("sysban:uniq");
    }

    # log in statushistory
    my $remote = LJ::get_remote();
    $banuntil = $opts{'bandays'} ? LJ::mysql_time($exptime) : "forever";

    LJ::statushistory_add(0, $remote, 'sysban_add',
                              "banid=$banid; status=active; " .
                              "bandate=" . LJ::mysql_time() . "; banuntil=$banuntil; " .
                              "what=$opts{'what'}; value=$opts{'value'}; " .
                              "note=$opts{'note'};");

    return $banid;
}


# <LJFUNC>
# name: LJ::sysban_validate
# des: determines whether a sysban can be added for a given value
# args: type, value
# des-type: the sysban type we're checking
# des-value: the value we're checking
# returns: nothing on success, error message on failure
# </LJFUNC>
sub sysban_validate {
    my ($what, $value, $opts) = @_;

    # bail early if the ban already exists
    return "This is already banned"
        if !$opts->{skipexisting} && LJ::sysban_check($what, $value);

    my $validate = {
        'ip' => sub {
            my $ip = shift;

            # check the protected-IP list against the value we would
            # actually STORE as well as what was typed. A v6 address widens to
            # its /64, so an address that isn't itself protected can cover one
            # that is; testing only the raw input would miss that.
            my $norm = LJ::ip_ban_normalize($ip);
            foreach my $candidate ($ip, (defined $norm && $norm ne $ip ? ($norm) : ())) {
                while (my ($ip_re, $reason) = each %LJ::UNBANNABLE_IPS) {
                    next unless $candidate =~ $ip_re;
                    keys %LJ::UNBANNABLE_IPS;   # reset the each() iterator
                    return LJ::bad_input("Cannot ban IP $candidate: " . LJ::ehtml($reason));
                }
            }

            # accept IPv6 as well as IPv4. A bare v6 address is banned
            # at its /64 (see LJ::ip_ban_normalize); other CIDR widths are
            # refused because sysban_check matches exact-or-/64 only, so a /48
            # would be stored as a ban that never fires.
            return 0 if defined LJ::ip_ban_normalize($ip);
            return "Format: xxx.xxx.xxx.xxx (IPv4), or an IPv6 address / <prefix>/64";
        },
        'uniq' => sub {
            my $uniq = shift;
            return $uniq =~ /^[a-zA-Z0-9]{15}$/ ?
                0 : "Invalid uniq: must be 15 digits/chars";
        },
        'email' => sub {
            my $email = shift;

            my @err;
            LJ::check_email($email, \@err);
            return @err ? shift @err : 0;
        },
        'email_domain' => sub {
            my $email_domain = shift;

            if ($email_domain =~ /^[^@]+\.[^@]+$/) {
                return 0;
            } else {
                return "Invalid email domain: $email_domain";
            }
        },
        'user' => sub {
            my $user = shift;

            my $u = LJ::load_user($user);
            return $u ? 0 : "Invalid user: $user";
        },
        'pay_cc' => sub {
            my $cc = shift;

            return $cc =~ /^\d{4}-\d{4}$/ ?
                0 : "Format: xxxx-xxxx (first four-last four)";

        },
        'msisdn' => sub {
            my $num = shift;
            return $num =~ /\d{10}/ ? 0 : 'Format: 10 digit MSISDN';
        },
    };

    # aliases to handlers above
    my @map = ('pay_user' => 'user',
               'pay_email' => 'email',
               'pay_uniq' => 'uniq',
               'support_user' => 'user',
               'support_email' => 'email',
               'support_uniq' => 'uniq',
               'lostpassword' => 'user',
               'talk_ip_test' => 'ip',
               'contentflag' => 'user',
               );

    while (my ($new, $existing) = splice(@map, 0, 2)) {
        $validate->{$new} = $validate->{$existing};
    }

    my $check = $validate->{$what} or return "Invalid sysban type";
    return $check->($value);
}

1;
