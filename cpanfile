# Perl modules the site needs beyond core Perl 5.38, for installing
# outside the Docker image (cpanm --installdeps .). The image gets most
# of these from Ubuntu packages instead; see docker/Dockerfile.
#
# Apache 2.4 with mod_perl 2 is also required, and is not on CPAN.
# A few libraries ship inside cgi-bin/ (TheSchwartz, Gearman client,
# DBI::Role and others) and are not listed here.

requires 'Authen::Passphrase';
requires 'Authen::WebAuthn';
requires 'CBOR::XS';
requires 'Cache::Memcached';
requires 'Class::Accessor';
requires 'Class::Autouse';
requires 'Class::Data::Inheritable';
requires 'Class::Trigger';
requires 'Compress::Zlib';
requires 'Crypt::Cracklib';
requires 'Crypt::DH';
requires 'Crypt::JWT';
requires 'Crypt::OpenSSL::RSA';
requires 'CryptX', '>= 0.087';
requires 'DBD::mysql';
requires 'DBI';
requires 'DateTime';
requires 'Digest::HMAC';
requires 'Digest::SHA';
requires 'Digest::SHA1';
requires 'GD';
requires 'GD::Graph';
requires 'Geo::IP::PurePerl';
requires 'GnuPG::Interface';
requires 'GTop';
requires 'HTML::Parser';
requires 'HTML::Tagset';
requires 'HTML::Template';
requires 'IO::Stringy';
requires 'IP::Country::Fast';
requires 'Image::Size';
requires 'Inline::C';
requires 'JSON';
requires 'LWP::Protocol::https';
requires 'LWP::UserAgent';
requires 'LWPx::ParanoidAgent';
requires 'MIME::Lite';
requires 'Mail::DKIM';
requires 'Mail::GnuPG';
requires 'MailTools';
requires 'Math::BigInt::GMP';
requires 'Math::Random::Secure';
requires 'Net::DNS';
requires 'Proc::ProcessTable';
requires 'RPC::XML';
requires 'SOAP::Lite';
requires 'String::CRC32';
requires 'Text::vCard';
requires 'URI';
requires 'URI::Fetch';
requires 'Unicode::CheckUTF8';
requires 'Unicode::MapUTF8';
requires 'XML::Atom';
requires 'XML::RSS';
requires 'XML::Simple';

on 'test' => sub {
    requires 'Test::More';
    requires 'DBD::SQLite';    # the job queue that LJ::Test fakes
};
