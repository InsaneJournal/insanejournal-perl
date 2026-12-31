# -*-perl-*-

use strict;
use Test::More;
use IO::Socket::INET;
use POSIX ();
use lib "$ENV{LJHOME}/cgi-bin";
use LJ::APIClient;

# The client only needs LJ::eurl from the rest of the site.
unless (defined &LJ::eurl) {
    no warnings 'once';
    *LJ::eurl = sub { my $s = shift; $s =~ s/([^\w.~-])/sprintf('%%%02X', ord $1)/ge; $s };
}

my $json = '[{"username":"examplecat","picid":12,"url":"x","comment":"<b>caf\u00e9</b>",'
         . '"keywords":["b","\u2192 arrow"],"default":true,"width":100,"height":90,"source_url":null},'
         . '{"username":"examplecat","picid":5,"url":"x","comment":"","keywords":["a"],'
         . '"default":false,"width":50,"height":50,"source_url":"https://example.com/cat.png"}]';

# A one-request-at-a-time HTTP server. Each connection gets the next
# scripted answer: [status, body] or 'hang'.
sub serve {
    my @answers = @_;
    my $srv = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, ReuseAddr => 1)
        or die "listen: $!";
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        foreach my $answer (@answers) {
            my $c = $srv->accept or last;
            while (my $line = <$c>) { last if $line =~ /^\r?\n$/ }
            if ($answer eq 'hang') { sleep 3; close $c; next; }
            my ($status, $body) = @$answer;
            print $c "HTTP/1.1 $status X\r\nContent-Type: application/json\r\n"
                   . "Content-Length: " . length($body) . "\r\nConnection: close\r\n\r\n$body";
            close $c;
        }
        POSIX::_exit(0);
    }
    return ($pid, "http://127.0.0.1:" . $srv->sockport);
}

my $u = { user => 'examplecat', userid => 1 };

{
    local %LJ::API_PAGES = (allpics => 'on', other => 'bogus');
    local $LJ::API_URL;
    is(LJ::APIClient->page_mode('allpics'), '', 'no API_URL: off');
    $LJ::API_URL = 'http://127.0.0.1:1';
    is(LJ::APIClient->page_mode('allpics'), 'on', 'listed page is on');
    is(LJ::APIClient->page_mode('other'), '', 'unknown mode is off');
    is(LJ::APIClient->page_mode('nope'), '', 'unlisted page is off');
}

{
    my ($pid, $url) = serve([200, $json]);
    local $LJ::API_URL = "$url/";
    my $info = LJ::APIClient->userpic_info($u);
    waitpid $pid, 0;
    ok($info, 'got userpic info');
    is_deeply([sort { $a <=> $b } keys %{ $info->{pic} }], [5, 12], 'both pics');
    is($info->{pic}{12}{width}, 100, 'width');
    is($info->{pic}{12}{state}, 'N', 'active');
    is($info->{comment}{12}, "<b>caf\xc3\xa9</b>", 'comment comes back as UTF-8 bytes');
    ok(!utf8::is_utf8($info->{comment}{12}), 'no wide-character flag');
    is($info->{kw}{"\xe2\x86\x92 arrow"}{picid}, 12, 'non-ASCII keyword as bytes');
    is($info->{kw}{a}{picid}, 5, 'keyword maps to its pic');
    is($info->{pic}{5}{url}, 'https://example.com/cat.png', 'source url kept');
    ok(!exists $info->{pic}{12}{url}, 'null source url left out');
    ok(!exists $info->{comment}{5}, 'empty comment left out');
}

{
    my ($pid, $url) = serve([404, '{"success":0,"error":"no"}']);
    local $LJ::API_URL = $url;
    local $LJ::API_RETRY_AFTER = 30;
    local $SIG{__WARN__} = sub { };
    is(LJ::APIClient->userpic_info($u), undef, '404 falls back');
    waitpid $pid, 0;

    my ($pid2, $url2) = serve([200, $json]);
    $LJ::API_URL = $url2;
    is(LJ::APIClient->userpic_info($u), undef, 'no calls for a while after a failure');
    kill 'TERM', $pid2;
    waitpid $pid2, 0;
}

{
    local $LJ::API_RETRY_AFTER = 0;
    my ($pid, $url) = serve('hang');
    local $LJ::API_URL = $url;
    local $LJ::API_TIMEOUT = 0.3;
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    LJ::APIClient::_reset_for_tests();
    my $t0 = time();
    is(LJ::APIClient->userpic_info($u), undef, 'hung API falls back');
    cmp_ok(time() - $t0, '<=', 2, 'within the timeout');
    like($warned[0] // '', qr/failed/, 'failure is logged');
    kill 'TERM', $pid;
    waitpid $pid, 0;
}

{
    LJ::APIClient::_reset_for_tests();
    my ($pid, $url) = serve([200, '{"not":"a list"}'], [200, '[{"picid":"x","width":1,"height":1}]']);
    local $LJ::API_URL = $url;
    local $LJ::API_RETRY_AFTER = 0;
    local $SIG{__WARN__} = sub { };
    is(LJ::APIClient->userpic_info($u), undef, 'non-list answer falls back');
    is(LJ::APIClient->userpic_info($u), undef, 'bad picid falls back');
    waitpid $pid, 0;
}

{
    my $perl = LJ::APIClient::icons_to_userpic_info(LJ::APIClient::_decode($json));
    $perl->{pic}{7} = { picid => 7, width => 1, height => 1, state => 'I' };
    my $api = LJ::APIClient::icons_to_userpic_info(LJ::APIClient::_decode($json));
    is_deeply([LJ::APIClient::diff_userpic_info($perl, $api)], [], 'inactive pics ignored, rest equal');

    $api->{comment}{12} = 'other';
    $api->{pic}{5}{width} = 60;
    delete $api->{kw}{a};
    is_deeply([LJ::APIClient::diff_userpic_info($perl, $api)],
              ['pic 5 width differs', 'pic 12 comment differs', 'keywords differ'], 'differences listed');
}

done_testing();
