# -*-perl-*-
#
# Lost-password and lost-username address matching (LJ::LostInfo). What this
# pins:
#
#   at providers that deliver name+tag to name's inbox, every +tag spelling
#   (and for Gmail, dotted and googlemail.com spellings) is one inbox;
#
#   Proton spellings that differ in dots, hyphens or underscores are too;
#
#   everywhere else, including Yahoo and AOL, the address must match exactly;
#
#   a reset link only ever goes to an address the account has on file;
#
#   the username lookup finds +tag accounts from the plain address and the
#   plain account from a +tag address, and nothing outside the inbox.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
use lib "$repo/cgi-bin";
require LJ::LostInfo;

my $L = 'LJ::LostInfo';

# --- inbox keys ------------------------------------------------------------

is($L->inbox_key('Jdoe+Rpchar@Gmail.com'), 'jdoe@gmail.com', "gmail +tag stripped, lowercased");
is($L->inbox_key('j.doe@googlemail.com'), 'jdoe@gmail.com', "gmail dots and googlemail folded");
is($L->inbox_key('bob+x@outlook.com'), 'bob@outlook.com', "outlook +tag stripped");
is($L->inbox_key('bob+x@icloud.com'), 'bob@icloud.com', "icloud +tag stripped");
is($L->inbox_key('bob+x@yahoo.com'), 'bob+x@yahoo.com', "yahoo keeps the +");
is($L->inbox_key('bob+x@aol.com'), 'bob+x@aol.com', "aol keeps the +");
is($L->inbox_key('b.ob@hotmail.com'), 'b.ob@hotmail.com', "dots only fold at gmail");
is($L->inbox_key('First.Last-x_y+ij@Proton.me'), 'firstlastxy@proton.me', "proton ignores dots, hyphens and underscores");
is($L->inbox_key('b-o_b@gmail.com'), 'b-o_b@gmail.com', "gmail ignores only dots");
is($L->inbox_key('b.ob@icloud.com'), 'b.ob@icloud.com', "icloud dots count");
is($L->inbox_key('b.ob@yahoo.com'), 'b.ob@yahoo.com', "yahoo dots count");
is($L->inbox_key('b.ob@example.org'), 'b.ob@example.org', "so do dots on any other domain");
is($L->inbox_key('._-@proton.me'), undef, "nothing but ignored characters is no inbox");
is($L->inbox_key('+x@gmail.com'), undef, "nothing before the tag is no inbox");
is($L->inbox_key('nope'), undef, "not an address");

ok($L->same_inbox('jdoe@gmail.com', 'jdoe+rpchar@gmail.com'), "plain and +tag gmail match");
ok(!$L->same_inbox('bob@yahoo.com', 'bob+x@yahoo.com'), "yahoo +tag is a different mailbox");
ok(!$L->same_inbox('bob@example.org', 'bob+x@example.org'), "unknown provider needs an exact match");
ok(!$L->same_inbox('bob@gmail.com', 'bob@outlook.com'), "different providers never match");

{
    local @LJ::PLUS_ADDRESS_DOMAINS = ('example.org');
    ok($L->same_inbox('bob@example.org', 'bob+x@example.org'), "configured list replaces the default");
    ok(!$L->same_inbox('bob@gmail.com', 'bob+x@gmail.com'), "...entirely");
}

# --- reset address ---------------------------------------------------------

package FakeU;
sub new { my ($c, %a) = @_; bless { %a }, $c }
sub email_raw { $_[0]{email} }
sub can_receive_password {
    my ($u, $e) = @_;
    return 0 unless $e;
    return 1 if lc $e eq lc $u->{email};
    return scalar grep { lc $_ eq lc $e } @{ $u->{history} || [] };
}
package main;

my $rpchar = FakeU->new(email => 'jdoe+rpchar@gmail.com', history => ['old+oldtag@gmail.com']);
is($L->reset_address($rpchar, ''), 'jdoe+rpchar@gmail.com', "blank box uses the current address");
is($L->reset_address($rpchar, 'jdoe+rpchar@gmail.com'), 'jdoe+rpchar@gmail.com', "exact current");
is($L->reset_address($rpchar, 'jdoe@gmail.com'), 'jdoe+rpchar@gmail.com',
   "plain inbox gets the link at the address on file");
is($L->reset_address($rpchar, 'j.doe+other@googlemail.com'), 'jdoe+rpchar@gmail.com',
   "any spelling of the inbox does");
is($L->reset_address($rpchar, 'old+oldtag@gmail.com'), 'old+oldtag@gmail.com', "exact past address keeps working");
is($L->reset_address($rpchar, 'old@gmail.com'), undef, "a past address's inbox is not widened");
is($L->reset_address($rpchar, 'someoneelse@gmail.com'), undef, "another inbox gets nothing");

my $yahoo = FakeU->new(email => 'bob+ij@yahoo.com');
is($L->reset_address($yahoo, 'bob@yahoo.com'), undef, "yahoo plain address is not the +tag account's");

# --- username lookup -------------------------------------------------------

our @EMAIL = (
    [1, 'jdoe@gmail.com'],
    [2, 'jdoe+rpchar@gmail.com'],
    [3, 'Jdoe+Otherrp@gmail.com'],
    [4, 'jdoe@googlemail.com'],
    [5, 'jdoex@gmail.com'],
    [6, 'jdoe+x@yahoo.com'],
    [7, 'bob+ij@yahoo.com'],
    [8, 'bob@yahoo.com'],
    [9, 'a_b+c@gmail.com'],
    [10, 'axb@gmail.com'],
    [11, 'axb+c@gmail.com'],
);

package FakeDB;
sub new { bless { sql => [] }, shift }
sub selectall_arrayref {
    my ($db, $sql, undef, @bind) = @_;
    push @{ $db->{sql} }, [ $sql, @bind ];
    my $n_in = () = ($sql =~ /IN \(([?,]+)\)/)[0] =~ /\?/g;
    my @in   = map { lc } @bind[0 .. $n_in - 1];
    my @like = map {
        my $p = $_; my $re = '';
        while (length $p) {
            if    ($p =~ s/^\\(.)//) { $re .= quotemeta $1 }
            elsif ($p =~ s/^%//)     { $re .= '.*' }
            elsif ($p =~ s/^_//)     { $re .= '.' }
            else  { $p =~ s/^(.)//;    $re .= quotemeta $1 }
        }
        qr/^$re$/i;
    } @bind[$n_in .. $#bind];
    return [ grep { my $e = lc $_->[1]; (grep { $_ eq $e } @in) || (grep { $e =~ $_ } @like) } @EMAIL ];
}
package main;

sub ids { [ sort { $a <=> $b } map { $_->[0] } @{ $_[0] } ] }
my $db = FakeDB->new;

is_deeply(ids($L->find_inbox_rows($db, 'jdoe@gmail.com')), [1, 2, 3, 4],
          "plain gmail finds +tag and googlemail accounts, not jdoex or yahoo");
$L->find_inbox_rows($db, 'jdoe@outlook.com');
like($db->{sql}[-1][0], qr/email IN \(\?(,\?)*\) OR email LIKE \?/, "stays on the email index");
is_deeply(ids($L->find_inbox_rows($db, 'jdoe+rpchar@gmail.com')), [1, 2, 3, 4],
          "a +tag address finds the whole inbox");
is_deeply(ids($L->find_inbox_rows($db, 'bob@yahoo.com')), [8], "yahoo plain finds only itself");
is_deeply(ids($L->find_inbox_rows($db, 'bob+ij@yahoo.com')), [7], "yahoo +tag finds only itself");
is_deeply(ids($L->find_inbox_rows($db, 'a_b@gmail.com')), [9], "LIKE wildcards in the address are escaped");
is_deeply(ids($L->find_inbox_rows($db, 'nobody@gmail.com')), [], "no rows for an unknown inbox");
is_deeply(ids($L->find_inbox_rows($db, 'not an address')), [], "garbage finds nothing");

{
    local @EMAIL = (
        [21, 'user.name@gmail.com'], [22, 'username@gmail.com'], [23, 'u.s.e.r.n.a.m.e+rp@googlemail.com'],
        [24, 'usernam.e+x@gmail.com'], [25, 'username2@gmail.com'], [26, 'user.name@outlook.com'],
        [27, 'user-name@proton.me'], [28, 'us.er_name+a@proton.me'], [29, 'user-name@gmail.com'],
        [30, 'jo@gmail.com'], [31, 'j.o+x@gmail.com'], [32, 'joe@gmail.com'],
    );
    is_deeply(ids($L->find_inbox_rows($db, $_)), [21, 22, 23, 24], "$_ finds every dotted spelling")
        for 'username@gmail.com', 'user.name@gmail.com', 'us.er.name+new@gmail.com';
    is_deeply(ids($L->find_inbox_rows($db, 'username@outlook.com')), [], "outlook dots must match");
    is_deeply(ids($L->find_inbox_rows($db, 'user.name@outlook.com')), [26], "...and do when typed");
    is_deeply(ids($L->find_inbox_rows($db, 'username@proton.me')), [27, 28], "proton punctuation is ignored");
    is_deeply(ids($L->find_inbox_rows($db, 'jo@gmail.com')), [30, 31], "short names work");
    is_deeply(ids($L->find_inbox_rows($db, 'user-name@gmail.com')), [29], "a hyphen counts at gmail");

    $L->find_inbox_rows($db, 'averylongusername@gmail.com');
    my ($sql, @bind) = @{ $db->{sql}[-1] };
    cmp_ok(scalar @bind, '<', 150, "a long name keeps the query small");
    is(scalar(grep { /^%/ } @bind), 0, "no pattern starts with a wildcard, so the index is used");
    is($sql =~ tr/?//, scalar @bind, "one placeholder per value");
}

my $dotted = FakeU->new(email => 'user.name@gmail.com', history => []);
is($L->reset_address($dotted, 'username@gmail.com'), 'user.name@gmail.com',
   "a reset asked for without the dot goes to the address on file");
my $odot = FakeU->new(email => 'user.name@outlook.com', history => []);
is($L->reset_address($odot, 'username@outlook.com'), undef, "but not where dots count");

# --- username reminder limit ----------------------------------------------

{
    my %MC;
    no warnings qw(redefine once);
    local *LJ::MemCache::add  = sub { my ($k, $v) = @_; return 0 if exists $MC{$k}; $MC{$k} = $v; 1 };
    local *LJ::MemCache::incr = sub { exists $MC{$_[0]} ? ++$MC{$_[0]} : undef };

    ok($L->username_rate_ok('jdoe@gmail.com'), "first reminder allowed");
    ok($L->username_rate_ok('jdoe+x@gmail.com'), "second, as another spelling of the inbox");
    ok($L->username_rate_ok('j.doe@gmail.com'), "third");
    ok(!$L->username_rate_ok('jdoe@gmail.com'), "fourth in the period is refused");
    ok($L->username_rate_ok('other@gmail.com'), "another inbox has its own count");
    ok($L->username_rate_ok('bob+x@yahoo.com'), "yahoo +tag counts separately...");
    ok($L->username_rate_ok('bob@yahoo.com'), "...from the plain address");

    local *LJ::MemCache::incr = sub { undef };
    ok($L->username_rate_ok('jdoe@gmail.com'), "no memcache allows the request");
}

my $src = do { local $/; open my $fh, "<", "$repo/htdocs/lostinfo.bml"; <$fh> };
my ($lostuser) = $src =~ /(if \(\$POST\{'lostuser'\}\).*)/s;
unlike($lostuser, qr/rate_log/, "username reminders no longer charge each journal's reset counter");

# --- hostile input ----------------------------------------------------------

for my $bad ('jdoe+x,attacker@gmail.com', 'jdoe+x attacker@gmail.com',
             'jdoe+<a@b.c>@gmail.com', "jdoe+x\r\nBcc: a\@b.c\@gmail.com",
             '"jdoe"@gmail.com', "\x{212A}ate\@gmail.com", 'jdoe@gmail.com,attacker@gmail.com') {
    (my $show = $bad) =~ s/[^\x20-\x7e]/?/g;
    is($L->inbox_key($bad), undef, "no inbox key for '$show'");
    ok(!$L->same_inbox($bad, 'jdoe+rpchar@gmail.com'), "...and it matches no inbox");
    is_deeply(ids($L->find_inbox_rows($db, $bad)), [], "...and finds no accounts");
    is($L->reset_address($rpchar, $bad), undef, "...and gets no reset link");
}
push @EMAIL, [12, 'kate@gmail.com'];
is_deeply(ids($L->find_inbox_rows($db, "\x{212A}ate\@gmail.com")), [], "non-ASCII never matches by case folding");
is_deeply(ids($L->find_inbox_rows($db, 'KATE@gmail.com')), [12], "ASCII case still folds");

{
    local @LJ::PLUS_ADDRESS_DOMAINS = ('gmail.com');
    my $d = FakeDB->new;
    $L->find_inbox_rows($d, 'jdoe@gmail.com');
    unlike(join(' ', @{ $d->{sql}[-1] }), qr/googlemail/, "only configured Gmail domains are queried");
}

{
    my @keys;
    no warnings qw(redefine once);
    local *LJ::MemCache::add  = sub { push @keys, $_[0]; 1 };
    local *LJ::MemCache::incr = sub { 1 };
    $L->username_rate_ok("vic tim\r\nset foo 0 0 1\r\n1\r\n\@x.org");
    like($keys[-1], qr/\Alostuser:[0-9a-f]{40}\z/, "memcache key is a fixed-shape hash");
}
