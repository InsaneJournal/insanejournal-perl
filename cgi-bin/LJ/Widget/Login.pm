package LJ::Widget::Login;

use strict;
use base qw(LJ::Widget);
use Carp qw(croak);

sub need_res { qw( stc/widgets/login.css js/md5.js js/login.js) }

sub render_body {
    my $class = shift;
    my %opts = @_;
    my $ret;

    my $remote = LJ::get_remote();
    return "" if $remote;

    my $nojs = $opts{nojs};
    my $user = $opts{user};

    my $getextra = $nojs ? '?nojs=1' : '';

    # Is this the login page?
    # If so treat ret value differently
    my $r = eval { Apache2::RequestUtil->request };
    my $isloginpage = 0;
    $isloginpage = 1 if ($r->uri eq '/login.bml');

    if (!$isloginpage && $opts{get_ret} == 1) {
        $getextra .= $getextra eq '' ? '?ret=1' : '&ret=1';
    }

    $ret .= "<form action='$LJ::SITEROOT/login.bml$getextra' method='post' class='lj_login_form' class='pkg'>\n";
    $ret .= LJ::form_auth();

    # No chal/response challenge fields: passwords are stored hashed (bcrypt),
    # so the server can't verify MD5(chal + MD5(password)) — that path always
    # rejected the password and was the cause of "correct password is
    # incorrect" reports from this form. All traffic is HTTPS, so submit the
    # cleartext password and let the server bcrypt-check it. Without these
    # fields, login.js (which keys off lj_login_chal/lj_login_response) skips
    # its hashing and leaves the cleartext password in the field for submission.

    my $referer = BML::get_client_header('Referer');
    if ($isloginpage && $opts{get_ret} == 1 && $referer) {
        my $eh_ref = LJ::ehtml($referer);
        $ret .= "<input type='hidden' name='ref' value='$eh_ref' />\n";
    }

    if (! $opts{get_ret} && $opts{ret_cur_page}) {
        # use current url as return destination after login, for inline login
        $ret .= LJ::html_hidden('ret', $LJ::SITEROOT . BML::get_uri());
    }

    $ret .= "<h2>" . LJ::Lang::ml('/login.bml.login.welcome', { 'sitename' => $LJ::SITENAMESHORT }) . "</h2>\n";
    $ret .= "<fieldset class='pkg nostyle'>\n";
    $ret .= "<label for='user' class='left'>" . LJ::Lang::ml('/login.bml.login.username') . "</label>\n";
    $ret .= "<input type='text' value='$user' name='user' id='user' class='text' size='18' maxlength='17' style='' />\n";
    $ret .= "</fieldset>\n";
    $ret .= "<fieldset class='pkg nostyle'>\n";
    $ret .= "<label for='lj_loginwidget_password' class='left'>" . LJ::Lang::ml('/login.bml.login.password') . "</label>\n";
    $ret .= "<input type='password' id='lj_loginwidget_password' name='password' class='lj_login_password text' size='20' maxlength='30' /><a href='$LJ::SITEROOT/lostinfo.bml' class='small-link'>" . LJ::Lang::ml('/login.bml.login.forget2') . "</a>\n";
    $ret .= "</fieldset>\n";
    $ret .= "<p><input type='checkbox' name='remember_me' id='remember_me' value='1' tabindex='4' /> <label for='remember_me'>Remember me</label></p>";

    # standard/secure links removed for now
    my $secure = "<p>";
    $secure .= "<img src='$LJ::IMGPREFIX/padlocked.gif' class='secure-image' width='20' height='16' alt='secure login' />";
    $secure .= LJ::Lang::ml('/login.bml.login.secure') . " | <a href='$LJ::SITEROOT/login.bml?nojs=1'>" . LJ::Lang::ml('/login.bml.login.standard') . "</a></p>";

    $ret .= "<p><input name='action:login' type='submit' value='" . LJ::Lang::ml('/login.bml.login.btn.login') . "' /> <a href='$LJ::SITEROOT/openid/' class='small-link'>" . LJ::Lang::ml('/login.bml.login.openid') . "</a></p>";

    # Old SSL/non-SSL "secure login" promo block removed: the entire site
    # is HTTPS-only now, so there's no insecure variant to upsell from.
    $ret .= LJ::help_icon('securelogin', '&nbsp;');

    if (LJ::are_hooks("login_formopts")) {
        $ret .= "<table>";
        $ret .= "<tr><td>" . LJ::Lang::ml('/login.bml.login.otheropts') . "</td><td style='white-space: nowrap'>\n";
        LJ::run_hooks("login_formopts", { 'ret' => \$ret });
        $ret .= "</td></tr></table>";
    }

    # Save offsite redirect uri between POSTs
    my $redir = $opts{get_ret} || $opts{post_ret};
    $ret .= LJ::html_hidden('ret', $redir) if $redir && $redir != 1;

    $ret .= "</form>\n";

    return $ret;
}

1;
