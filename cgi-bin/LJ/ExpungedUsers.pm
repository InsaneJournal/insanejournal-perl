#!/usr/bin/perl

package LJ::ExpungedUsers;

# Usernames that can be claimed with a rename token: expunged journals, and
# the old names of parked journals, which are held by purged placeholders.
# expunged_users keeps a row for every name that was ever freed, so each
# query joins the user table to keep only names whose holder is still purged
# and still carries that name (a claimed name's holder has been moved aside
# to an ex_ name).

use strict;
use Carp qw(croak);
use Digest::MD5 ();

# Upper bound for one list query, so an unusual filter combination that
# can't use an index fails fast instead of tying up the primary.
our $QUERY_SECONDS = 3;

# A rare filter can walk the whole table (millions of rows) before it fills
# a page, so every page, and every timeout, is cached for a while; repeat
# visits and reloads cost nothing.
our $CACHE_SECONDS = 600;

our %SORTS = (
    recent => "e.expunge_time DESC, e.user",
    az     => "e.user",
);

my $AVAILABLE_JOIN =
    "FROM expunged_users e " .
    "JOIN user u ON u.userid=e.userid AND u.user=e.user AND u.statusvis='X' ";

sub _dbr {
    my $dbr = LJ::get_db_reader() or die "unable to contact global reader";
    return $dbr;
}

# Most recently freed names, newest first, as [ name, freed_time ].
sub load_recent {
    my ($class, %opts) = @_;
    my $within = delete $opts{within} || 3600;
    my $limit  = int(delete $opts{limit} || 100);
    croak "invalid arguments: " . join(",", keys %opts) if %opts;

    my $dbr = _dbr();
    my $rows = $dbr->selectall_arrayref(
        "SELECT e.user, e.expunge_time $AVAILABLE_JOIN" .
        "WHERE e.expunge_time > UNIX_TIMESTAMP() - ? AND e.user NOT LIKE 'ex\\_%' " .
        "ORDER BY e.expunge_time DESC LIMIT $limit", undef, $within);
    die $dbr->errstr if $dbr->err;
    return @$rows;
}

# The SQL condition and binds for a set of list filters:
#   letter    first character: a-z, or '0' for any digit
#   plain     letters only (no digits or underscores)
#   maxlen    at most this many characters
#   contains  this text anywhere in the name
sub filter_sql {
    my ($class, %f) = @_;
    my @where = ("e.user NOT LIKE 'ex\\_%'");
    my @bind;

    my $letter = lc(defined $f{letter} ? $f{letter} : '');
    if ($letter =~ /^[a-z]$/) {
        push @where, "e.user LIKE ?";
        push @bind, "$letter%";
    } elsif ($letter eq '0') {
        push @where, "e.user REGEXP '^[0-9]'";
    }

    push @where, "e.user REGEXP '^[a-z]+\$'" if $f{plain};

    if (my $max = int($f{maxlen} || 0)) {
        push @where, "CHAR_LENGTH(e.user) <= ?";
        push @bind, $max;
    }

    my $contains = lc($f{contains} || '');
    $contains =~ s/[^a-z0-9_]//g;
    if (length $contains) {
        (my $like = $contains) =~ s/_/\\_/g;
        push @where, "e.user LIKE ?";
        push @bind, "%$like%";
    }

    return (join(" AND ", @where), @bind);
}

# One page of available names matching the filters (see filter_sql), as
# [ name, freed_time ] rows, plus whether another page follows. Dies with
# "too slow" when the query hits the time limit.
sub search {
    my ($class, %opts) = @_;
    my $sort  = $SORTS{ $opts{sort} || 'recent' } || $SORTS{recent};
    my $limit = int($opts{limit} || 200);
    my $page  = int($opts{page} || 1);
    $page = 1 if $page < 1;
    my $offset = ($page - 1) * $limit;

    my ($where, @bind) = $class->filter_sql(%opts);

    my $key = "expunged_list:" . Digest::MD5::md5_hex(join("\0", $sort, $limit, $offset, $where, @bind));
    if (my $hit = LJ::MemCache::get($key)) {
        die "too slow\n" if $hit->{slow};
        return ($hit->{rows}, $hit->{more});
    }

    my $dbr = _dbr();
    my $sql = "SELECT e.user, e.expunge_time $AVAILABLE_JOIN" .
              "WHERE $where ORDER BY $sort LIMIT " . ($limit + 1) . " OFFSET $offset";
    my $rows = $dbr->selectall_arrayref(
        "SET STATEMENT max_statement_time=$QUERY_SECONDS FOR $sql", undef, @bind);
    if ($dbr->err) {
        if ($dbr->errstr =~ /max_statement_time|interrupted/i) {
            LJ::MemCache::set($key, { slow => 1 }, $CACHE_SECONDS);
            die "too slow\n";
        }
        die $dbr->errstr;
    }
    my $more = @$rows > $limit ? 1 : 0;
    splice(@$rows, $limit) if $more;
    LJ::MemCache::set($key, { rows => $rows, more => $more }, $CACHE_SECONDS);
    return ($rows, $more);
}

# The user object for $user if that name is available, else nothing.
sub load_single_user {
    my $class = shift;
    my $user  = LJ::canonical_username(shift)
        or return;

    my $u = LJ::load_user($user);
    return unless $u && $u->is_expunged;
    return if $u->user =~ /^ex_/;
    return $u;
}

# Up to 10 available names starting with $user, as [ name, freed_time ].
sub fuzzy_load_user {
    my $class = shift;
    my $user  = LJ::canonical_username(shift)
        or return;
    (my $like = $user) =~ s/_/\\_/g;

    my $dbr = _dbr();
    my $rows = $dbr->selectall_arrayref(
        "SELECT e.user, e.expunge_time $AVAILABLE_JOIN" .
        "WHERE e.user LIKE ? AND e.user NOT LIKE 'ex\\_%' ORDER BY e.user LIMIT 10",
        undef, "$like%");
    die $dbr->errstr if $dbr->err;
    return @$rows;
}

1;
