# -*-perl-*-
#
# A SELECT naming a column the table does not have fails at run time, and every
# keyring read is written `selectall_arrayref(...) || []`, so the failure
# renders as an empty table rather than an error. In the support tool's notice
# history that is silent, and it is the one place an agent looks to see
# whether a theft victim was warned. No local test touches a real database, so
# this checks the column names in the source against the schema instead.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__);
    "$base/..";
}) }

sub slurp { my $f = shift; local $/; open my $fh, "<", $f or die "$f: $!"; return <$fh>; }

# --- the schema: CREATE TABLE, then the alters in file order -----------------
my $schema = slurp("$repo/bin/upgrading/update-db-general.pl");
my %cols;
while ($schema =~ /CREATE TABLE (master_\w+) \((.*?)\n\)/sg) {
    my ($t, $body) = ($1, $2);
    foreach my $line (split /\n/, $body) {
        my ($w) = $line =~ /^\s*(\w+)/ or next;
        next if $w =~ /^(PRIMARY|KEY|UNIQUE|INDEX)$/;
        $cols{$t}{$w} = 1;
    }
}
while ($schema =~ /ALTER TABLE (master_\w+) (ADD|DROP) (?:COLUMN )?(\w+)/g) {
    if ($2 eq 'ADD') { $cols{$1}{$3} = 1 } else { delete $cols{$1}{$3} }
}
ok(scalar(keys %cols) >= 20, "found the keyring tables in the schema");
ok($cols{master_notify_log}{timesent}, "and their columns");

# --- the queries --------------------------------------------------------------
my @files = (
    "$repo/cgi-bin/LJ/MasterAccount.pm",
    glob("$repo/cgi-bin/LJ/MasterAccount/*.pm"),
    glob("$repo/htdocs/keyring/*.bml"),
    "$repo/htdocs/admin/keyring.bml",
    "$repo/bin/maint/master_reap.pl",
    "$repo/htdocs/rename/use.bml",
);

my ($checked, @bad) = (0);
foreach my $f (@files) {
    my $src = slurp($f);
    # "SELECT a, b " . "FROM t" is how long queries are written here; join the
    # pieces so each query is one literal.
    $src =~ s/"\s*\.\s*"//g;
    while ($src =~ /"(SELECT\s[^"]*?)"/g) {
        my $sql = $1;
        my ($sel, $t, $rest) = $sql =~ /^SELECT\s+(.*?)\s+FROM\s+(master_\w+)\b(.*)$/s or next;
        next unless $cols{$t};
        next if $rest =~ /\bJOIN\b/i || $rest =~ /^\s*,/;
        my @names;
        foreach my $p (split /,/, $sel) {
            $p =~ s/^\s+|\s+$//g;
            next if $p =~ /\(/ || $p =~ /^(\*|\d+|DISTINCT\b)/i;
            push @names, (split /\s+/, $p)[0];
        }
        push @names, $1 while $rest =~ /\b(?:WHERE|AND|OR|BY)\s+(\w+)/gi;
        foreach my $n (@names) {
            next if $n =~ /^(NOT|NULL|IN)$/i;
            $checked++;
            push @bad, "$t.$n in " . (split m{/}, $f)[-1] unless $cols{$t}{$n};
        }
    }
}
ok($checked > 100, "checked $checked column references");
is_deeply(\@bad, [], "every column a keyring query names exists")
    or diag(join "\n", @bad);
