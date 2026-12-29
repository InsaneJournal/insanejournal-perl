package LJ;
use strict;

# <LJFUNC>
# name: LJ::days_in_month
# class: time
# des: Figures out the number of days in a month.
# args: month, year?
# des-month: Month
# des-year: Year.  Necessary for February.  If undefined or zero, function
#           will return 29.
# returns: Number of days in that month in that year.
# </LJFUNC>
sub days_in_month
{
    my ($month, $year) = @_;
    if ($month == 2)
    {
        return 29 unless $year;  # assume largest
        if ($year % 4 == 0)
        {
          # years divisible by 400 are leap years
          return 29 if ($year % 400 == 0);

          # if they're divisible by 100, they aren't.
          return 28 if ($year % 100 == 0);

          # otherwise, if divisible by 4, they are.
          return 29;
        }
    }
    return ((31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)[$month-1]);
}

sub day_of_week
{
    my ($year, $month, $day) = @_;
    my $time = eval { Time::Local::timelocal(0,0,0,$day,$month-1,$year) };
    return undef if $@;
    return (localtime($time))[6];
}

# <LJFUNC>
# class: time
# name: LJ::http_to_time
# des: Converts HTTP date to Unix time.
# info: Wrapper around HTTP::Date::str2time.
#       See also [func[LJ::time_to_http]].
# args: string
# des-string: HTTP Date.  See RFC 2616 for format.
# returns: integer; Unix time.
# </LJFUNC>
sub http_to_time {
    my $string = shift;
    return HTTP::Date::str2time($string);
}

sub mysqldate_to_time {
    my ($string, $gmt) = @_;
    return undef unless $string =~ /^(\d\d\d\d)-(\d\d)-(\d\d)(?: (\d\d):(\d\d)(?::(\d\d))?)?$/;
    my ($y, $mon, $d, $h, $min, $s) = ($1, $2, $3, $4, $5, $6);
    # Reject MySQL zero-dates ('0000-00-00 …'). Time::Local::timegm
    # croaks with "Month '-1' out of range 0..11" when we pass $mon-1
    # for a zero month, which historically nuked the expunge-users
    # worker on every pass that hit a row with statusvisdate=0.
    return undef if $mon == 0 || $d == 0;
    my $calc = sub {
        $gmt ?
            Time::Local::timegm($s, $min, $h, $d, $mon-1, $y) :
            Time::Local::timelocal($s, $min, $h, $d, $mon-1, $y);
    };

    # try to do it.  it'll die if the day is bogus
    my $ret = eval { $calc->(); };
    return $ret unless $@;

    # then fix the day up, if so.
    my $max_day = LJ::days_in_month($mon, $y);
    $d = $max_day if $d > $max_day;
    return $calc->();
}

# <LJFUNC>
# class: time
# name: LJ::time_to_http
# des: Converts a Unix time to an HTTP date.
# info: Wrapper around HTTP::Date::time2str to make an
#       HTTP date (RFC 1123 format)  See also [func[LJ::http_to_time]].
# args: time
# des-time: Integer; Unix time.
# returns: String; RFC 1123 date.
# </LJFUNC>
sub time_to_http {
    my $time = shift;
    return HTTP::Date::time2str($time);
}

# <LJFUNC>
# name: LJ::time_to_cookie
# des: Converts unix time to format expected in a Set-Cookie header
# args: time
# des-time: unix time
# returns: string; Date/Time in format expected by cookie.
# </LJFUNC>
sub time_to_cookie {
    my $time = shift;
    $time = time() unless defined $time;

    my ($sec,$min,$hour,$mday,$mon,$year,$wday,$yday,$isdst) = gmtime($time);
    $year+=1900;

    my @day = qw{Sunday Monday Tuesday Wednesday Thursday Friday Saturday};
    my @month = qw{Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec};

    return sprintf("$day[$wday], %02d-$month[$mon]-%04d %02d:%02d:%02d GMT",
                   $mday, $year, $hour, $min, $sec);
}

# https://www.w3.org/TR/NOTE-datetime
# https://www.w3.org/TR/xmlschema-2/#dateTime
sub time_to_w3c {
    my ($time, $ofs) = @_;
    my ($sec,$min,$hour,$mday,$mon,$year,$wday,$yday,$isdst) = gmtime($time);

    $mon++;
    $year += 1900;

    $ofs =~ s/([\-+]\d\d)(\d\d)/$1:$2/;
    $ofs = 'Z' if $ofs =~ /0000$/;
    return sprintf("%04d-%02d-%02dT%02d:%02d:%02d$ofs",
                   $year, $mon, $mday,
                   $hour, $min, $sec);
}

# <LJFUNC>
# name: LJ::mysql_time
# des:
# class: time
# info:
# args:
# des-:
# returns:
# </LJFUNC>
sub mysql_time
{
    my ($time, $gmt) = @_;
    $time ||= time();
    my @ltime = $gmt ? gmtime($time) : localtime($time);
    return sprintf("%04d-%02d-%02d %02d:%02d:%02d",
                   $ltime[5]+1900,
                   $ltime[4]+1,
                   $ltime[3],
                   $ltime[2],
                   $ltime[1],
                   $ltime[0]);
}

# helper: a friendly one-liner listing the time formats we accept
sub _time_format_help {
    my $msg = shift;
    return ($msg ? "$msg " : "")
         . "Give a duration (e.g. '30m', '36 hours', '7d', '2 weeks', "
         . "'3 months') counted from now, or an absolute date "
         . "(e.g. '2026-06-18', '2026-06-18 09:00', '06/18/2026', "
         . "'June 18 2026') or 'tomorrow'. Note: 'm'=minutes, 'mo'=months.";
}

# helper: parse "June 18, 2026" / "Jun 18 2026" / "18 June 2026"
# returns (year, month, day) or empty list
sub _parse_named_month {
    my $s = lc shift;
    my %mon = (jan=>1, feb=>2, mar=>3, apr=>4, may=>5, jun=>6,
               jul=>7, aug=>8, sep=>9, oct=>10, nov=>11, dec=>12);
    my $names = join '|', keys %mon;
    if ($s =~ /^($names)[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})$/) {
        return ($3, $mon{$1}, $2);
    }
    if ($s =~ /^(\d{1,2})(?:st|nd|rd|th)?\s+($names)[a-z]*\.?,?\s+(\d{4})$/) {
        return ($3, $mon{$2}, $1);
    }
    return ();
}

# <LJFUNC>
# name: LJ::parse_duration_or_date
# class: time
# des: User-friendly parser for an admin-supplied time. Accepts a relative
#      duration ("7d", "2 weeks", "36 hours") counted from now, or an
#      absolute date/datetime ("2026-06-18", "2026-06-18 09:00",
#      "06/18/2026", "June 18 2026"), or the keyword "tomorrow". All times
#      are interpreted in the server's local timezone. A bare date with no
#      time resolves to 00:00 (start) of that day.
# args: str, hint?
# des-str: the time spec string.
# des-hint: optional disambiguator -- 'for' forces relative-duration parsing,
#           'until' forces absolute-date parsing. Omit to auto-detect.
# returns: ($epoch, undef) on success, or (undef, $error_message) on failure.
#          $epoch is a unix timestamp.
# </LJFUNC>
sub parse_duration_or_date {
    my ($str, $hint) = @_;
    $str = defined $str ? $str : '';
    $str =~ s/^\s+//; $str =~ s/\s+$//;
    return (undef, LJ::_time_format_help("No time given.")) unless length $str;

    my $now = time();
    my $want_abs = (defined $hint && lc($hint) eq 'until');
    my $want_rel = (defined $hint && lc($hint) eq 'for');

    my $rel = lc $str;
    $rel =~ s/^in\s+//;   # allow "in 7 days"

    # ---- relative duration ----
    unless ($want_abs) {
        my %mult = (
            m => 60, min => 60, mins => 60, minute => 60, minutes => 60,
            h => 3600, hr => 3600, hrs => 3600, hour => 3600, hours => 3600,
            d => 86400, day => 86400, days => 86400,
            w => 604800, wk => 604800, wks => 604800, week => 604800, weeks => 604800,
            mo => 2592000, mon => 2592000, month => 2592000, months => 2592000,
            y => 31536000, yr => 31536000, yrs => 31536000, year => 31536000, years => 31536000,
        );
        if ($rel =~ /^(\d+(?:\.\d+)?)\s*([a-z]+)$/) {
            my ($n, $unit) = ($1, $2);
            if (my $mul = $mult{$unit}) {
                return (int($now + $n * $mul), undef);
            }
            return (undef, LJ::_time_format_help("Unknown duration unit '$unit'."));
        }
        return (undef, LJ::_time_format_help("Couldn't read '$str' as a duration."))
            if $want_rel;
    }

    # ---- "tomorrow" ----
    if (!$want_rel && $rel eq 'tomorrow') {
        my @t = localtime($now + 86400);
        return (Time::Local::timelocal(0, 0, 0, $t[3], $t[4], $t[5] + 1900), undef);
    }

    # ---- absolute date / datetime ----
    unless ($want_rel) {
        my ($y, $mon, $d, $H, $Min, $S);
        if ($str =~ m{^(\d{4})[-/](\d{1,2})[-/](\d{1,2})(?:[ T](\d{1,2}):(\d{2})(?::(\d{2}))?)?$}) {
            ($y, $mon, $d, $H, $Min, $S) = ($1, $2, $3, $4, $5, $6);     # ISO YYYY-MM-DD
        }
        elsif ($str =~ m{^(\d{1,2})/(\d{1,2})/(\d{4})(?:[ T](\d{1,2}):(\d{2})(?::(\d{2}))?)?$}) {
            ($mon, $d, $y, $H, $Min, $S) = ($1, $2, $3, $4, $5, $6);     # US MM/DD/YYYY
        }
        elsif (my @ymd = LJ::_parse_named_month($str)) {
            ($y, $mon, $d) = @ymd;
        }
        if (defined $y) {
            $H ||= 0; $Min ||= 0; $S ||= 0;
            return (undef, "Month must be 1-12 (got '$mon').") if $mon < 1 || $mon > 12;
            return (undef, "Day must be 1-31 (got '$d').")     if $d < 1 || $d > 31;
            return (undef, "Hour must be 0-23 (got '$H').")    if $H > 23;
            my $epoch = eval { Time::Local::timelocal($S, $Min, $H, $d, $mon - 1, $y) };
            return (undef, "That isn't a real date.") if $@ || !defined $epoch;
            return ($epoch, undef);
        }
    }

    return (undef, LJ::_time_format_help("Couldn't understand the time '$str'."));
}

# gets date in MySQL format, produces s2dateformat
# s1 dateformat is:
# "%a %W %b %M %y %Y %c %m %e %d %D %p %i %l %h %k %H"
# sample string:
# Tue Tuesday Sep September 03 2003 9 09 30 30 30th AM 22 9 09 9 09
# Thu Thursday Oct October 03 2003 10 10 2 02 2nd AM 33 9 09 9 09

sub alldatepart_s1
{
    my $time = shift;
    my ($sec,$min,$hour,$mday,$mon,$year,$wday) =
        gmtime(LJ::mysqldate_to_time($time, 1));
    my $ret = "";

    $ret .= LJ::Lang::day_short($wday+1) . " " .
      LJ::Lang::day_long($wday+1) . " " .
      LJ::Lang::month_short($mon+1) . " " .
      LJ::Lang::month_long($mon+1) . " " .
      sprintf("%02d %04d %d %02d %d %02d %d%s ",
              $year % 100, $year + 1900, $mon+1, $mon+1,
              $mday, $mday, $mday, LJ::Lang::day_ord($mday));
    $ret .= $hour < 12 ? "AM " : "PM ";
    $ret .= sprintf("%02d %d %02d %d %02d", $min,
                    ($hour+11)%12 + 1,
                    ($hour+ 11)%12 +1,
                    $hour,
                    $hour);

    return $ret;
}


# gets date in MySQL format, produces s2dateformat
# s2 dateformat is: yyyy mm dd hh mm ss day_of_week
sub alldatepart_s2
{
    my $time = shift;
    my ($sec,$min,$hour,$mday,$mon,$year,$wday) =
        gmtime(LJ::mysqldate_to_time($time, 1));
    return
        sprintf("%04d %02d %02d %02d %02d %02d %01d",
                $year+1900,
                $mon+1,
                $mday,
                $hour,
                $min,
                $sec,
                $wday);
}

# convert a time like "20070401120323" to "2007-04-01 12:03:23"
# only statushistory currently formats dates like this
sub statushistory_time {
    my $time = shift;
    $time =~ s/(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)/$1-$2-$3 $4:$5:$6/;
    return $time;
}

# <LJFUNC>
# class: time
# name: LJ::ago_text
# des: Converts integer seconds to English time span
# info: Turns a number of seconds into the largest possible unit of
#       time. "2 weeks", "4 days", or "20 hours".
# returns: A string with the number of largest units found
# args: secondsold
# des-secondsold: The number of seconds from now something was made.
# </LJFUNC>
sub ago_text
{
    my $secondsold = shift;
    return $BML::ML{'time.ago.never'} unless defined $secondsold;
    my $num;
    my $unit;
    if ($secondsold >= 60*60*24*7) {
        $num = int($secondsold / (60*60*24*7));
        return BML::ml('time.ago.week', {'num' => $num});
    } elsif ($secondsold >= 60*60*24) {
        $num = int($secondsold / (60*60*24));
        return BML::ml('time.ago.day', {'num' => $num});
    } elsif ($secondsold >= 60*60) {
        $num = int($secondsold / (60*60));
        return BML::ml('time.ago.hour', {'num' => $num});
    } elsif ($secondsold >= 60) {
        $num = int($secondsold / (60));
        return BML::ml('time.ago.minute', {'num' => $num});
    } else {
        $num = $secondsold;
        return BML::ml('time.ago.second', {'num' => $num});
    }
}

# Given a year, month, and day; calculate the age in years compared to now. May return a negative number or
# zero if called in such a way as would cause those.

sub calc_age {
    my ($year, $mon, $day) = @_;

    $year += 0; # Force all the numeric context, so 0s become false.
    $mon  += 0;
    $day  += 0;

    my ($cday, $cmon, $cyear) = (gmtime)[3,4,5];
    $cmon  += 1;    # Normalize the month to 1-12
    $cyear += 1900; # Normalize the year

    return unless $year;
    my $age = $cyear - $year;

    return $age unless $mon;

    # Sometime this year they will be $age, subtract one if we haven't hit their birthdate yet.
    $age -= 1 if $cmon < $mon;
    return $age unless $day;

    # Sometime this month they will be $age, subtract one if we haven't hit their birthdate yet.
    $age -= 1 if ($cday < $day && $cmon == $mon);

    return $age;
}



1;
