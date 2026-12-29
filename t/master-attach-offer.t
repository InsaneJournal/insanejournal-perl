# -*-perl-*-
#
# Getting a keyring onto a journal that is being created somewhere else.
#
# www cannot see the keyring cookie -- that is the whole point of the separate
# origin -- so a creation page reached from an invite link in a mail has no
# way to know the visitor holds a keyring. Rather than create an unlinked
# journal with no hint that it could have been otherwise, the page asks the
# question and sends the answer to the one origin that can answer it, which
# mints the proof exactly as the dashboard button does.

use strict;
use Test::More 'no_plan';
use File::Basename ();

my $repo;
BEGIN { $repo = ($ENV{LJHOME} ? $ENV{LJHOME} : do {
    my $base = File::Basename::dirname(__FILE__); "$base/.." }) }

my $slurp = sub {
    open my $fh, "<", "$repo/$_[0]" or die "$_[0]: $!";
    local $/; return <$fh>;
};
my $create = $slurp->("htdocs/create.bml");
my $attach = $slurp->("htdocs/keyring/attach.bml");
my $proof  = $slurp->("htdocs/keyring/proof.bml");

# The block on the form, not the proof-peek block at the top of the page.
my ($block) = $create =~ /\n(\s*if \(\$kr_handle\) \{\s*\n\s*\$ret \.=.*?)\n\s*\$ret \.= "<div style='width:600; text-align: center'>"/s;
my ($offer) = ($block || '') =~ /(elsif \(LJ::MasterAccount->enabled\) \{.*)/s;

note("the creation page offers the keyring route when it has no proof");
{
    ok($block, "found the keyring block on the form");
    like($block, qr/keyring_link/, "a proof still gets the tick-box");
    ok($offer, "and no proof gets the offer");
    like($offer || '', qr/keyring\/attach\.bml/, "which points at the keyring origin");
    like($offer || '', qr/\.keyring\.offer/, "with its own wording");
    unlike($offer || '', qr/keyring_link|html_check/, "the offer is never a tick-box -- www cannot authorise a link");
}

note("the tick-box names the keyring it links to");
{
    # The proof behind the tick-box rides in a cookie set by whatever link the
    # browser followed, and that link can come from someone else's keyring.
    # The masked address is how the person creating the journal can tell.
    my ($tick) = ($block || '') =~ /(if \(\$kr_handle\) \{.*?)\n\s*\}\n\s*elsif/s;
    ok($tick, "found the tick-box branch");
    like($tick || '', qr/mask_email\(\$kr_acct->\{email\}\)/, "it masks the proof's keyring address");
    like($tick || '', qr/BML::ml\('\.keyring\.link', \{ email =>/, "and puts it in the label");
    my $text = $slurp->("htdocs/create.bml.text");
    like($text, qr/^\.keyring\.link=.*\[\[email\]\]/m, "the label has a place for it");
    like($create, qr/\$kr_acct = \$kr_proof && .*?LJ::MasterAccount->load\(\$kr_proof->\{masterid\}\)/s,
         "the address is the proof's keyring, loaded, not anything from the request");
}

note("the invite code rides along, and only if it is a code");
{
    my $carried = quotemeta(q{code=" . LJ::eurl(lc $code)});
    like($offer, qr/$carried/, "the code is carried, url-escaped");
    like($offer, qr/\$code =~ \/\\A\[a-zA-Z0-9\]\{12\}\\z\//, "only when it is the shape a code is");
    like($offer, qr/LJ::ehtml\(\$attach\)/, "and the href is escaped into the page");
}

note("the keyring side reads the session, and mints nothing itself");
{
    like($attach, qr/require_session/, "a keyring session is required");
    like($attach, qr/action='\$LJ::MASTER_SITEROOT\/keyring\/proof\.bml'/, "it posts to proof.bml");
    like($attach, qr/form_auth\(session => \$sess,\s*uri => '\/keyring\/proof\.bml'\)/,
         "with a token minted for that endpoint");
    like($attach, qr/action => 'autolink'/, "for the autolink action");
    unlike($attach, qr/Proof->mint|->mint\(/, "and mints nothing of its own");
    unlike($attach, qr/LJ::form_auth\(\)/, "no site token on the keyring origin");
}

note("a code from the URL is validated before it is used or shown");
{
    like($attach, qr/\$code = '' unless \$code =~ \/\\A\[a-zA-Z0-9\]\{12\}\\z\//,
         "anything that is not a code becomes no code");
    like($attach, qr/LJ::ehtml\(lc \$code\)/, "and it is escaped where it is shown");
    # the same shape proof.bml will accept, so the trip cannot promise
    # something the mint then drops
    like($proof, qr/\$code =~ \/\\A\[a-zA-Z0-9\]\{12\}\\z\//, "proof.bml applies the same rule");
}

note("minting stays POST-only and on the keyring origin");
{
    like($proof, qr/return \$fail->\('method'\) unless LJ::did_post\(\)/, "proof.bml is POST only");
    like($proof, qr/check_form_auth/, "and token-checked");
    my ($dest) = $proof =~ /(my \$dest = .*?;\n.*?\n.*?;)/s;
    like($dest, qr/\$LJ::SITEROOT\/create\.bml/, "the destination is built here, not taken from the form");
    unlike($attach, qr/dest\s*=>/, "so the attach page cannot choose one");
}

1;
