#!/usr/bin/perl
#
# Sends the 30-day notice for one batch of notice-tier candidates.
#
#   send-notices.pl --batch=N [--max=1000] [--rate=2] [--random] [--commit]
#
# Works inbox by inbox. For each queued notice-tier account in the batch it
# re-checks the account live, then for each inbox the account is noticed at
# (its own address, or every maintainer's for an asylum) gathers every other
# queued notice-tier account of that inbox, from any batch, re-checks those
# too, and sends one email listing them all. So an inbox hears once, with one
# date, however its journals were batched.
#
# An account that has become active or excluded is marked 'kept'. One that
# now belongs in another tier has its tier changed so park-batch.pl picks it
# up, except when the only reason it can't be mailed is a complaint, repeated
# soft bounces, or a manual block: its 30 days start now without an email,
# so a complaint never gets a journal parked early.
#
# Rows are marked 'noticed' just before their email is queued, and put back
# if the send is refused, so a crash can't make a second run mail them again.
# One run at a time.
#
# Throttling: run once a day with --max set to that day's allowance; the
# probe week is --random --max=1000. The run refuses to start, and stops
# part-way, when inboxes noticed in the last 7 days (counted once their
# bounces have had 15 minutes to come back) bounce over --max-bounce or
# complain over --max-complaint, or when this run alone collects
# --max-run-bounces hard bounces. Creating $LJHOME/temp/purge-stop stops a
# run at the next email.
#
# Without --commit it re-checks and groups, prints what it would send (no
# addresses, only their domains), and writes nothing. It must run with the
# prod config: a beta install shares the database but not the site name or
# links.

use strict;
use warnings;
use Getopt::Long;
use List::Util qw(shuffle);

require "$ENV{'LJHOME'}/cgi-bin/ljlib.pl";
require LJ::Purge;
require LJ::Purge::Batch;
# ljlib and LJ::Purge are loaded at run time, so their package variables
# look unused to the compiler.
no warnings 'once';

my ($batch, $commit, $random);
my $max             = 1000;
my $rate            = 2;
my $notice_days     = 30;
my $max_bounce      = 0.05;
my $max_complaint   = 0.001;
my $max_run_bounces = 30;
GetOptions(
    'batch=i'           => \$batch,
    'max=i'             => \$max,
    'rate=f'            => \$rate,
    'random'            => \$random,
    'commit'            => \$commit,
    'notice-days=i'     => \$notice_days,
    'max-bounce=f'      => \$max_bounce,
    'max-complaint=f'   => \$max_complaint,
    'max-run-bounces=i' => \$max_run_bounces,
) or die "bad options\n";
die "usage: $0 --batch=N [--max=1000] [--rate=2] [--random] [--commit]\n" unless $batch;

# The emails carry this install's name and links. A beta or test install
# shares the prod database, so mailing from one would send real members a
# test site's name and links.
my $prod_root = $LJ::PURGE_NOTICE_SITEROOT || 'https://www.insanejournal.com';
die "Refusing to send from $LJ::SITEROOT ($LJ::SITENAMESHORT); run this with the prod config.\n"
    if $commit && ($LJ::SITEROOT ne $prod_root || ($LJ::SITENAMESHORT || '') =~ /beta|test/i);

my $dbh = LJ::get_db_writer() or die "no db writer\n";
if ($commit) {
    $dbh->selectrow_array("SELECT GET_LOCK('purge_send_notices', 0)")
        or die "Another send-notices run is in progress.\n";
}

my $stop_file = "$ENV{LJHOME}/temp/purge-stop";
my $rows = $dbh->selectall_arrayref(
    "SELECT userid, user, parkname FROM purge_candidate " .
    "WHERE batch=? AND tier='notice' AND state='queued' ORDER BY userid",
    { Slice => {} }, $batch);
die "query failed: " . $dbh->errstr . "\n" if $dbh->err;
@$rows = shuffle @$rows if $random;
printf "%s batch %d: %d queued notice-tier accounts; sending up to %d emails\n",
    ($commit ? "Noticing" : "Dry run for"), $batch, scalar(@$rows), $max;

my %count = LJ::Purge::Batch->send_notices(
    rows            => $rows,
    batch           => $batch,
    max             => $max,
    rate            => $rate,
    commit          => $commit,
    notice_days     => $notice_days,
    max_bounce      => $max_bounce,
    max_complaint   => $max_complaint,
    max_run_bounces => $max_run_bounces,
    stop            => sub { -e $stop_file ? "stop file $stop_file found" : undef },
);
print join(", ", map { "$_ $count{$_}" } sort keys %count), "\n";
$dbh->selectrow_array("SELECT RELEASE_LOCK('purge_send_notices')") if $commit;
die "Look at the bounces before going on.\n" if $count{held};
