# -*-perl-*-
#
# The "if this wasn't you" links must not be the easy thing to press.
#
# Someone who has just linked their own journal gets the follow-up mail, often
# reads it on a phone, follows its only link and presses the only button on
# the page -- removing the journal they just added. The mail is right to carry
# that link, but the page it leads to must not offer nothing but "remove".
# Keeping is offered first, and only the explicit remove button acts.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }
my $slurp = sub { open my $fh, "<", "$repo/$_[0]" or die "$_[0]: $!"; local $/; <$fh> };
my $page = $slurp->("htdocs/keyring/linkconfirm.bml");
my $text = $slurp->("htdocs/keyring/linkconfirm.bml.text");

for my $mode (qw(undo pwundo)) {
    note("the $mode page");
    my ($branch) = $page =~ /(if \(\(\$GET\{mode\} \|\| \$POST\{mode\} \|\| ''\) eq '$mode'\) \{.*?\n    \})/s;
    ok($branch, "found the $mode branch");

    my $guard = index($branch, q|if (!@errors && !$POST{remove}) {|);
    my $act   = $mode eq 'undo' ? index($branch, 'unlink_journal(')
                                : index($branch, 'JournalPassword->undo(');
    cmp_ok($guard, '>', 0, "a POST without the remove button changes nothing");
    cmp_ok($act, '>', $guard, "and that check comes before the act");
    like(substr($branch, $guard, $act - $guard), qr/return;/, "returning before it is reached");

    my $keep   = index($branch, "name='keep'");
    my $remove = index($branch, "name='remove'");
    cmp_ok($keep, '>', 0, "there is a keep button");
    cmp_ok($remove, '>', $keep, "and it comes first, so Enter keeps");
    unlike($branch, qr/type='submit' value=/, "the old single submit is gone");
}

note("the mails say first that nothing is needed");
{
    for my $ev (qw(link_confirm journal_password_change)) {
        my ($body) = $text =~ /^\.mail\.$ev\.body<<\n(.*?)\n\.\n/ms;
        ok($body, "found the $ev mail");
        my $nothing = index($body, "If you did this, there is nothing more to do.");
        my $link    = index($body, "[[undo]]");
        cmp_ok($nothing, '>', 0, "$ev says so");
        cmp_ok($link, '>', $nothing, "before it offers the link");
    }
}

note("the confirmation page no longer sends people to that mail's link");
{
    my ($done) = $text =~ /^\.done\.recovery=(.*)$/m;
    unlike($done, qr/has a link to undo/, "it does not point at the undo link");
    like($done, qr/nothing to do with it/, "and says the mail needs nothing from them");
}

1;
