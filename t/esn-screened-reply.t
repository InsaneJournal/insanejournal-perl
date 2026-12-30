# -*-perl-*-

# Notifications about replies to screened comments: the quoted comment
# must not reach someone who can't see it on the site, and a reply that
# is screened after its notification was queued must not be mailed.

use strict;
use Test::More 'no_plan';
use lib "$ENV{LJHOME}/cgi-bin";
require 'ljlib.pl';
require 'talklib.pl';

use LJ::ESN;
use LJ::Event;
use LJ::Test qw(temp_user);

my %mail;   # userid -> plain-text body of the last notification
local $LJ::_T_EMAIL_NOTIFICATION = sub {
    my ($u, $body) = @_;
    $mail{$u->userid} = $body;
    return 1;
};

my $owner     = temp_user();
my $commenter = temp_user();
my $tracker   = temp_user();

my $entry = $owner->t_post_fake_entry;
ok($entry, "owner posted an entry");

my $secret = "screened words " . rand();
my $parent = $entry->t_enter_comment(u => $commenter, state => 'S',
                                     body => $secret);
ok($parent && $parent->is_screened, "screened comment posted");

# a reply that is visible while the comment it answers is screened: the
# state left behind when the owner re-screens the parent after replying
my $reply = $parent->t_reply(u => $owner, body => "owner's answer");
ok($reply && ! $reply->is_screened, "visible reply under a screened comment");

# the quote, per reader
unlike($reply->parent_text_for_email($tracker, 'text'), qr/\Q$secret\E/,
       "tracker isn't shown the screened comment");
is($reply->parent_text_for_email($tracker, 'text'), "(You can't view this comment.)",
   "tracker is told it's hidden");
like($reply->parent_text_for_email($commenter, 'text'), qr/\Q$secret\E/,
     "the comment's author still sees their own words");
like($reply->parent_text_for_email($owner, 'html'), qr/\Q$secret\E/,
     "the journal owner still sees it");

my $text = $reply->format_text_mail($tracker);
unlike($text, qr/\Q$secret\E/, "text mail to tracker omits the screened comment");
unlike($text, qr/\Q${\ $commenter->user }\E/, "text mail to tracker doesn't name its author");
my $html = $reply->format_html_mail($tracker);
unlike($html, qr/\Q$secret\E/, "html mail to tracker omits the screened comment");
unlike($html, qr/\Q${\ $commenter->user }\E/, "html mail to tracker doesn't name its author");

# the reply form in the owner's "screened comment" mail already says that
# replying unscreens it, so it posts without the extra confirmation
like($parent->format_html_mail($owner), qr/name="confirm_unscreen"/,
     "owner's mail form carries confirm_unscreen for a screened comment");
unlike($reply->format_html_mail($owner), qr/confirm_unscreen/,
       "no confirm_unscreen for a visible comment");

# delivery is re-checked when the per-subscription job runs
my $subsc = $tracker->subscribe(event   => "JournalNewComment",
                                method  => "Email",
                                journal => $owner);
ok($subsc, "tracker subscribed to the journal's comments");

my $run_process_sub = sub {
    my $cmt = shift;
    %mail = ();
    LJ::Comment->reset_singletons;
    my $evt = LJ::Event::JournalNewComment->new($cmt);
    my $job = FakeJob->new([ $tracker->userid, $subsc->id, [ $evt->raw_params ] ]);
    LJ::Worker::ProcessSub->work($job);
    return $job;
};

my $visible = $parent->t_reply(u => $owner, body => "second answer");
my $job = $run_process_sub->($visible);
ok($job->{completed}, "job completed");
ok($mail{$tracker->userid}, "visible reply is mailed");
like($mail{$tracker->userid}, qr/second answer/, "mail carries the reply");
unlike($mail{$tracker->userid}, qr/\Q$secret\E/, "delivered mail omits the screened comment");

my $later = $parent->t_reply(u => $owner, body => "third answer");
LJ::Talk::screen_comment($owner, $entry->jitemid, $later->jtalkid);
$job = $run_process_sub->($later);
ok($job->{completed}, "job completed");
ok(! $mail{$tracker->userid}, "reply screened before delivery isn't mailed");

my $gone = $parent->t_reply(u => $owner, body => "fourth answer");
LJ::delete_comments($owner, 'L', $entry->jitemid, $gone->jtalkid);
$job = $run_process_sub->($gone);
ok($job->{completed}, "job completed");
ok(! $mail{$tracker->userid}, "reply deleted before delivery isn't mailed");

package FakeJob;
sub new { my ($class, $arg) = @_; return bless { arg => $arg }, $class }
sub arg { $_[0]{arg} }
sub completed { $_[0]{completed} = 1 }
sub jobid { 0 }
