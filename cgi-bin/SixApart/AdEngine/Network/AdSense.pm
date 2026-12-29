
package SixApart::AdEngine::Network::AdSense;
use base 'SixApart::AdEngine::Network';
use strict;
use warnings;
use Carp;
use fields qw(
              client_id
              );


sub init {
    my SixApart::AdEngine::Network::AdSense $self = shift;
    croak "Need client id" unless($self->{client_id} =~ /^(pub|ca)-\w+$/);
}

sub verify_client_id {
    my SixApart::AdEngine::Network::AdSense $self = shift;
    $self->has_unsafe("client_id")
        unless $self->{client_id} =~/^[a-z0-9\-_]*$/;
}


sub make_ad_string {
    my SixApart::AdEngine::Network::AdSense $self = shift;
    my SixApart::AdEngine::Params $params = shift;
    my SixApart::AdEngine::Policy $policy = shift;
    my SixApart::AdEngine         $engine = shift;

    my $width    = $params->dimension->width || '';
    my $height   = $params->dimension->height || '';
    my $format   = $self->google_ad_format($params->dimension);
    my $country  = $params->locale->country;
    my $language = $params->locale->language;
    my $url      = $self->ejs_string($params->page->url || '');


    my $data = qq{
<script type="text/javascript">
    // <![CDATA[
    google_ad_width  = $width;
    google_ad_height = $height;
    google_ad_format = "$format";
    google_ad_type = "text";
    google_page_url = $url;
    google_color_border = "FFFFFF";
    google_color_bg = "FFFFFF";
    google_color_link = "0000CC";
    google_color_url = "00CC00";
    google_color_text = "222222";
};

    if (my $alternate_url = $self->SUPER::alternate_url($width, $height)) {
        $data .= "    google_alternate_ad_url = \"$alternate_url\";\n";
    }

    $data .= "    google_language = \"$language\";\n" if $language;
    $data .= "    google_country = \"$country\";\n" if $country;


    $data .= $policy->adsense_extra($params);

    $data .= "    google_ad_client = \"$self->{client_id}\";\n"
          unless $data =~ /google_ad_client/;

    $data .= "    google_adtest = 'on';\n" if $engine->testing;

    $data .= qq{
    // ]]>
</script>
<script type="text/javascript" src="https://pagead2.googlesyndication.com/pagead/show_ads.js"></script>
};

}

sub google_ad_format {
    my SixApart::AdEngine::Network::AdSense $self = shift;
    my SixApart::AdEngine::Param::Dimension $dimension = shift;

    my $width  = int( $dimension->width );
    my $height = int( $dimension->height );

    if ($width  == 160 &&
        $height == 600) {
        return '160x600_as'  # wide skyscraper
    } elsif ($width  == 728 &&
             $height == 90) {
        return '728x90_as'   # leaderboard
    } elsif ($width  == 180 &&
             $height == 150) {
        return '180x150_as'   # small rectangle
    } elsif ($width  == 300 &&
             $height == 250) {
        return '300x250_as'   # medium rectangle
    } elsif ($width  == 336 &&
             $height == 280) {
        return '336x280_as'   # large rectangle
    } elsif ($width  == 728 &&
             $height == 15) {
        return '728x15_0ads_al_s'   # wider text unit
    } elsif ($width  == 468 &&
             $height == 15) {
        return '468x15_0ads_al'   # text unit
    } else {
        croak "Unknown ad type with ${width}x$height";
    }

}

1;
