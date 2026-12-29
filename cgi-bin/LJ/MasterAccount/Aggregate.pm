package LJ::MasterAccount::Aggregate;
use strict;

use LJ::MasterAccount;
# The same path modperl_subs.pl preloads it under, so the two share one %INC
# entry and a page never loads it twice; outside Apache this is the load.
require "$ENV{'LJHOME'}/cgi-bin/accountcodes.pl";

# Read-only views across every journal on a keyring: paid items with their
# redemption codes, and invite codes with who used them. Each row names the
# journal it belongs to, and that is the whole point -- the per-account pages
# already show one journal's items; this shows all of them at once, labelled.
#
# Nothing here writes. There is no redemption, no code generation, no
# purchase. Anything actionable happens on the existing pages, as the journal
# signed in there, which the link on each unused row leads to. Re-implementing
# money-adjacent flows against a different authentication model would be a far
# larger change than a list.
#
# Paid items are matched the way the per-account page matches them: by the
# recipient userid, or by the recipient email where it is a linked journal's
# CURRENT, VALIDATED address. The validated qualifier is what keeps the second
# arm honest across accounts. Validating an address means clicking a link sent
# to it, so a keyring cannot point a linked journal at a stranger's address
# and read what was delivered there without already controlling that mailbox
# -- and whoever controls the mailbox was sent those codes when they were
# delivered. An unvalidated address matches nothing here, exactly as it
# matches nothing on the journal's own page.

sub _db { return LJ::get_db_reader(); }

# Rows per page: the caller's choice if it asks, the default otherwise, and
# never above the ceiling whatever was asked for.
sub pagesize {
    my ($want) = @_;
    my $n = ($want && $want =~ /\A\d+\z/ && $want > 0) ? $want : ($LJ::MASTER_AGGREGATE_PAGESIZE || 100);
    my $max = $LJ::MASTER_AGGREGATE_PAGESIZE_MAX || 500;
    return $n > $max ? $max : $n;
}

# The journals this keyring may see: its active links, and only those. A
# per-account filter is honoured only when the account is one of them -- a
# userid from outside the keyring answers as though it had nothing, which is
# the same answer as an empty journal and discloses nothing.
sub _scope {
    my ($masterid, $only) = @_;
    my $ids = LJ::MasterAccount->links($masterid) || [];
    return [] unless @$ids;
    if ($only) {
        return [ grep { $_ == $only } @$ids ];
    }
    return [ @$ids ];
}

# Runs $sql once per chunk of userids, with the chunk spliced into the one
# "IN (%s)" placeholder, and returns the concatenated rows. A keyring with
# hundreds of journals would otherwise hand the optimiser a single enormous
# IN list against half-million-row tables.
sub _chunked {
    my ($dbr, $sql, $ids, @more) = @_;
    my $chunk = $LJ::MASTER_AGGREGATE_IN_CHUNK || 200;
    my @rows;
    my @ids = @$ids;
    while (@ids) {
        my @batch = splice @ids, 0, $chunk;
        my $q = sprintf($sql, join(",", ("?") x @batch));
        my $got = $dbr->selectall_arrayref($q, { Slice => {} }, @batch, @more) || [];
        push @rows, @$got;
    }
    return \@rows;
}

# Server-side pagination over the merged, sorted set. Paginating inside each
# chunk's query would be wrong -- a LIMIT per chunk is not a LIMIT over the
# whole -- and at hundreds to a few thousand index-served rows the merge is
# cheap. Returns (page_of_rows, page, pages, total).
sub _paginate {
    my ($rows, $page, $per) = @_;
    my $size = pagesize($per);
    my $total = scalar @$rows;
    my $pages = $total ? int(($total + $size - 1) / $size) : 1;
    $page = 1 unless $page && $page =~ /\A\d+\z/ && $page >= 1;
    $page = $pages if $page > $pages;
    my $from = ($page - 1) * $size;
    my $to   = $from + $size - 1;
    $to = $total - 1 if $to > $total - 1;
    my @slice = $total ? @$rows[$from .. $to] : ();
    return (\@slice, $page, $pages, $total);
}

# --- paid items ------------------------------------------------------------------

# Completed paid items for every journal on the keyring, newest first. Each
# row carries the userid it is attributed to and the same facts the
# per-account page shows for it. Returns { rows, page, pages, total, scope }
# or undef when the feature is off.
#
#   opts: userid => only this journal (must be on the keyring); page => N;
#         per => rows per page; unused => 1 to leave out anything already used
sub paid_items {
    my (undef, $masterid, %opts) = @_;
    return undef unless LJ::MasterAccount->enabled && $masterid;
    my $scope = _scope($masterid, $opts{userid});
    return { rows => [], page => 1, pages => 1, total => 0, scope => $scope }
        unless @$scope;
    my $dbr = _db() or return undef;

    my $items = _chunked($dbr,
        "SELECT pi.piid, pi.payid, pi.item, pi.subitem, pi.qty, pi.amt, " .
        "pi.token, pi.tokenid, pi.rcptid, p.daterecv " .
        "FROM payitems pi JOIN payments p ON p.payid = pi.payid " .
        "WHERE pi.status = 'done' AND pi.rcptid IN (%s)",
        $scope);

    # The email arm: each linked journal's current address, only where that
    # address is validated. An item matched this way is attributed to the
    # journal whose address it is; the same address validated on two linked
    # journals goes to the first in keyring order.
    my %seen = map { $_->{piid} => 1 } @$items;
    my %owner_of_email;
    my $us = LJ::load_userids(@$scope);
    for my $uid (@$scope) {
        my $u = $us->{$uid} or next;
        next unless $u->is_validated;
        my $e = lc($u->email_raw // '');
        next unless length $e;
        $owner_of_email{$e} //= $uid;
    }
    if (%owner_of_email) {
        my $by_email = _chunked($dbr,
            "SELECT pi.piid, pi.payid, pi.item, pi.subitem, pi.qty, pi.amt, " .
            "pi.token, pi.tokenid, pi.rcptid, pi.rcptemail, p.daterecv " .
            "FROM payitems pi JOIN payments p ON p.payid = pi.payid " .
            "WHERE pi.status = 'done' AND LOWER(pi.rcptemail) IN (%s)",
            [ sort keys %owner_of_email ]);
        for my $pi (@$by_email) {
            next if $seen{ $pi->{piid} }++;
            $pi->{owner} = $owner_of_email{ lc($pi->{rcptemail} // '') } or next;
            $pi->{via_email} = 1;
            push @$items, $pi;
        }
    }

    # Newest delivery first, exactly as the per-account page orders; done here
    # because the rows arrive one chunk at a time.
    @$items = sort { ($b->{daterecv} cmp $a->{daterecv}) || ($b->{piid} <=> $a->{piid}) } @$items;

    # The per-type lookups the per-account page does one row at a time are
    # batched here across the whole set, one statement per kind.
    my (@acct, @rename, @rename5, @coupon);
    for my $pi (@$items) {
        my $item = $pi->{item};
        if    ($item =~ /^(paidacct|perm|permplus|insaneuserpics)$/) { push @acct, $pi }
        elsif ($item eq 'rename')  { push @rename, $pi }
        elsif ($item eq 'rename5') { push @rename5, $pi if defined $pi->{tokenid} && $pi->{tokenid} > 0 }
        elsif ($item eq 'coupon')  { push @coupon, $pi if $pi->{token} }
        # anything else is not something the per-account page shows either,
        # and a wider set here would be the aggregate disclosing more than the
        # page it summarises
    }

    my %acct_by_piid;
    if (@acct) {
        my $rows = _chunked($dbr,
            "SELECT api.piid, ac.acid, ac.auth, ac.rcptid AS used_by " .
            "FROM acctpayitem api JOIN acctcode ac ON ac.acid = api.acid " .
            "WHERE api.piid IN (%s)",
            [ map { $_->{piid} } @acct ]);
        $acct_by_piid{ $_->{piid} } = $_ for @$rows;
    }

    my %rename_by_key;   # "payid:renid" -> row
    if (@rename || @rename5) {
        # a single token is one renid; a 5-pack is the five ending at tokenid
        my @keys;
        push @keys, [ $_->{payid}, $_->{tokenid}, $_->{tokenid} ] for @rename;
        push @keys, [ $_->{payid}, $_->{tokenid} - 4, $_->{tokenid} ] for @rename5;
        my $chunk = $LJ::MASTER_AGGREGATE_IN_CHUNK || 200;
        while (@keys) {
            my @batch = splice @keys, 0, $chunk;
            my $where = join " OR ", ("(payid = ? AND renid BETWEEN ? AND ?)") x @batch;
            my $rows = $dbr->selectall_arrayref(
                "SELECT payid, renid, token, fromuser, touser, rendate FROM renames WHERE $where ORDER BY renid",
                { Slice => {} }, map { @$_ } @batch) || [];
            $rename_by_key{"$_->{payid}:$_->{renid}"} = $_ for @$rows;
        }
    }

    my %coupon_used;   # cpid -> payid it was spent in
    if (@coupon) {
        my $rows = _chunked($dbr,
            "SELECT cpid, payid FROM coupon WHERE cpid IN (%s)",
            [ map { $_->{tokenid} } @coupon ]);
        $coupon_used{ $_->{cpid} } = $_->{payid} for @$rows;
    }

    my %label = (
        perm            => "Permanently Insane Account",
        permplus        => "Permanently Insane + Permanent Userpics",
        insaneuserpics  => "Permanent Extra Userpics",
    );

    my @out;
    for my $pi (@$items) {
        my $item = $pi->{item};
        my %row = (
            piid      => $pi->{piid},
            userid    => $pi->{owner} || $pi->{rcptid},
            via_email => $pi->{via_email} ? 1 : 0,
            delivered => $pi->{daterecv},
        );
        if ($item =~ /^(paidacct|perm|permplus|insaneuserpics)$/) {
            my $ac = $acct_by_piid{ $pi->{piid} } or next;
            $row{kind}    = 'acct';
            $row{label}   = $item eq 'paidacct' ? "Paid Account ($pi->{qty} months)" : $label{$item};
            $row{code}    = LJ::acct_code_encode($ac->{acid}, $ac->{auth});
            $row{used}    = $ac->{used_by} ? 1 : 0;
            $row{used_by} = $ac->{used_by} || undef;
        }
        elsif ($item eq 'rename') {
            my $rn = $rename_by_key{"$pi->{payid}:$pi->{tokenid}"} or next;
            $row{kind}  = 'rename';
            $row{label} = "Rename Token";
            $row{code}  = sprintf("%06x%s", $rn->{renid}, $rn->{token});
            _rename_used(\%row, $rn);
        }
        elsif ($item eq 'rename5') {
            next unless defined $pi->{tokenid} && $pi->{tokenid} > 0;
            my @sub;
            for my $renid (($pi->{tokenid} - 4) .. $pi->{tokenid}) {
                my $rn = $rename_by_key{"$pi->{payid}:$renid"} or next;
                my %s = ( code => sprintf("%06x%s", $rn->{renid}, $rn->{token}) );
                _rename_used(\%s, $rn);
                push @sub, \%s;
            }
            next unless @sub;
            $row{kind}  = 'rename5';
            $row{label} = "Rename Token (5-pack)";
            $row{sub_codes} = \@sub;
        }
        elsif ($item eq 'coupon') {
            next unless $pi->{token};
            my $spent = $coupon_used{ $pi->{tokenid} };
            $row{kind}      = 'coupon';
            $row{label}     = sprintf("\$%d Coupon", $pi->{amt} || 0);
            $row{code}      = $pi->{token};
            $row{used}      = ($spent && $spent > 0) ? 1 : 0;
            $row{used_note} = $row{used} ? "Used in payment #$spent" : undef;
        }
        else { next }
        push @out, \%row;
    }

    @out = _only_unused(\@out) if $opts{unused};
    my ($page, $pageno, $pages, $total) = _paginate(\@out, $opts{page}, $opts{per});
    return { rows => $page, page => $pageno, pages => $pages, total => $total, scope => $scope };
}

# Drops used rows. A 5-pack is kept while any code in it is unused, and is
# shown with only those codes -- the pack was bought once, the codes are spent
# one at a time.
sub _only_unused {
    my ($rows) = @_;
    my @keep;
    for my $r (@$rows) {
        if ($r->{sub_codes}) {
            my @left = grep { !$_->{used} } @{ $r->{sub_codes} };
            next unless @left;
            push @keep, { %$r, sub_codes => \@left };
        } else {
            push @keep, $r unless $r->{used};
        }
    }
    return @keep;
}

# A rename row's own columns are stamped at rename time and are the record;
# they are not re-resolved, so a later rename of either side does not rewrite
# the receipt.
sub _rename_used {
    my ($row, $rn) = @_;
    if ($rn->{fromuser} && $rn->{touser}) {
        $row->{used} = 1;
        $row->{used_rename} = { from => $rn->{fromuser}, to => $rn->{touser}, on => $rn->{rendate} };
    } else {
        $row->{used} = 0;
    }
}

# --- invite codes ------------------------------------------------------------------

# Every invite code held by a journal on the keyring, with whether it has
# been used and by whom. The account type comes from the paid item the code
# was minted from, if any; a code with no paid item is an ordinary free one.
# One LEFT JOIN rather than the per-account page's two lookups per code;
# acctpayitem is unique on acid, so the join cannot fan out.
sub invite_codes {
    my (undef, $masterid, %opts) = @_;
    return undef unless LJ::MasterAccount->enabled && $masterid;
    my $scope = _scope($masterid, $opts{userid});
    return { rows => [], page => 1, pages => 1, total => 0, scope => $scope }
        unless @$scope;
    my $dbr = _db() or return undef;

    my $codes = _chunked($dbr,
        "SELECT ac.acid, ac.userid, ac.rcptid, ac.auth, pi.item, pi.qty " .
        "FROM acctcode ac " .
        "LEFT JOIN acctpayitem api ON api.acid = ac.acid " .
        "LEFT JOIN payitems pi ON pi.piid = api.piid " .
        "WHERE ac.userid IN (%s)",
        $scope);

    # Unused first within a journal, then by code, and journals in keyring
    # order -- the same ordering as the per-account page, applied across all
    # of them.
    my %order; my $i = 0; $order{$_} = $i++ for @$scope;
    @$codes = sort {
        ($order{$a->{userid}} <=> $order{$b->{userid}})
        || (($a->{rcptid} || 0) <=> ($b->{rcptid} || 0))
        || ($a->{acid} <=> $b->{acid})
    } @$codes;

    my @out;
    for my $c (@$codes) {
        my $type = "Free Patient";
        if (defined $c->{item}) {
            if    ($c->{item} eq 'perm')           { $type = "Permanently Insane" }
            elsif ($c->{item} eq 'permplus')       { $type = "Permanent Extra Userpics" }
            elsif ($c->{item} eq 'insaneuserpics') { $type = "Insane Userpics" }
            else { $type = "Self-Commited[Paid] for " . (($c->{qty} || 0) + 0) . " Months" }
        }
        push @out, {
            acid    => $c->{acid},
            userid  => $c->{userid},
            code    => LJ::acct_code_encode($c->{acid}, $c->{auth}),
            used    => $c->{rcptid} ? 1 : 0,
            used_by => $c->{rcptid} || undef,
            type    => $type,
        };
    }

    @out = grep { !$_->{used} } @out if $opts{unused};
    my ($page, $pageno, $pages, $total) = _paginate(\@out, $opts{page}, $opts{per});
    return { rows => $page, page => $pageno, pages => $pages, total => $total, scope => $scope };
}

# --- paging control ------------------------------------------------------------------

# The page numbers worth showing for a run of pages: the first and last, and a
# window around the current one, with a gap marker where numbers are skipped.
# "1 2 3 ... 22 23" on page 1 of 23; "1 ... 10 11 12 ... 23" on page 11.
# Returns a list of page numbers and undef for a gap.
sub page_run {
    my (undef, $page, $pages, $around) = @_;
    $around //= 1;
    return (1) if $pages <= 1;
    my %show = (1 => 1, $pages => 1);
    $show{$_} = 1 for grep { $_ >= 1 && $_ <= $pages } (($page - $around) .. ($page + $around));
    # the first pages are offered as a short run, the last as a pair
    $show{$_} = 1 for grep { $_ <= $pages } (1 .. 1 + $around + 1);
    $show{$_} = 1 for grep { $_ >= 1 } (($pages - $around) .. $pages);
    my @out; my $last = 0;
    for my $n (sort { $a <=> $b } keys %show) {
        push @out, undef if $n > $last + 1;
        push @out, $n; $last = $n;
    }
    return @out;
}

1;
