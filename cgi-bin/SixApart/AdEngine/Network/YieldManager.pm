
package SixApart::AdEngine::Network::YieldManager;
use base 'SixApart::AdEngine::Network';
use strict;
use warnings;
use Carp;

sub init {
    my SixApart::AdEngine::Network::YieldManager $self = shift;
}

sub make_ad_string {
    my SixApart::AdEngine::Network::YieldManager $self = shift;
    my SixApart::AdEngine::Params $params = shift;
    my SixApart::AdEngine::Policy $policy = shift;

    my $width    = $params->dimension->width;
    my $height   = $params->dimension->height;
    my $country  = $params->locale->country;
    my $language = $params->locale->language;
    my $channel  = uc($params->page->channel);

    my ($gender, $age, $categories, $accttype);
    my @categories;
    if ($params->person) {
        $gender     = $params->person->gender;
        $age        = $params->person->age;
        $categories = $params->person->categories(50);
        @categories = split /,/, $categories; # FIXME, categories has a retarded calling interface
        $accttype   = $params->person->accttype;
    }

    my $section  = $policy->YMSectionID($channel);

    my $data = qq{
<script type="text/javascript" src="https://content.yieldmanager.com/rmtag3.js"></script>
<script type="text/javascript">
    // <![CDATA[
    var rm_host = "https://ad.yieldmanager.com";
    var rm_section_id = '$section';
    var rm_iframe_tags = 1;
};

    $data .= "    rmAddCustomKey('channel=$channel');\n" if $channel;
    $data .= "    rmAddCustomKey('gen=$gender');\n" if $gender;
    $data .= "    rmAddCustomKey('age=$age');\n" if $age;
    $data .= "    rmAddCustomKey('country=$country');\n" if $country;
    $data .= "    rmAddCustomKey('lang=$language');\n" if $language;
    $data .= "    rmAddCustomKey('accttype=$accttype');\n" if $accttype;

    foreach my $category (@categories) {
      $data .= "    rmAddCustomKey('cat=$category');\n";
    }


    $data .= $policy->yieldmanager_extra($params);

    $data .= qq{
    rmShowAd("${width}x${height}");
    // ]]>
</script>
};

}

1;
