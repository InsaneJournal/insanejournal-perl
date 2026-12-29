# syntax=docker/dockerfile:1
#
# Image for the InsaneJournal Perl site: Apache 2.4 + mod_perl 2 on
# Ubuntu 24.04. One image serves the web tier, the background workers
# and the maintenance jobs; the command picks the role (see
# docker/entrypoint.sh).
#
#   docker build -f docker/Dockerfile -t insanejournal-perl .
#
# Two stages:
#   base  system packages and Perl modules. Slow to build and rarely
#         changes, so build it on its own and reuse it:
#           docker build -f docker/Dockerfile --target base -t ij-base .
#   app   the code from this repository on top of base.
#
# A site with private code (payments, local pages) builds its own image
# FROM this one and copies its files over /home/lj; see docs/docker.md.

FROM ubuntu:24.04 AS base

ENV DEBIAN_FRONTEND=noninteractive

# Upgrade first: the ubuntu image lags the security pocket, and install
# alone won't update packages already in it.
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y \
       apache2 \
       apache2-dev \
       libapache2-mod-perl2 \
       libapache2-mod-perl2-dev \
       libclass-accessor-perl \
       libclass-autouse-perl \
       libclass-trigger-perl \
       libdbd-mysql-perl \
       libdbd-sqlite3-perl \
       libdbi-perl \
       libdatetime-perl \
       libdigest-hmac-perl \
       libdigest-sha-perl \
       libgd-perl \
       libgd-graph-perl \
       libhtml-parser-perl \
       libhtml-tagset-perl \
       libhtml-template-perl \
       libio-stringy-perl \
       libimage-size-perl \
       liblwpx-paranoidagent-perl \
       libwww-perl \
       liblwp-protocol-https-perl \
       libjson-perl \
       libcache-memcached-perl \
       libmime-lite-perl \
       libmailtools-perl \
       libmath-bigint-gmp-perl \
       perl-modules-5.38 \
       libnet-dns-perl \
       libnet-perl \
       librpc-xml-perl \
       libsoap-lite-perl \
       libstring-crc32-perl \
       liburi-perl \
       libxml-atom-perl \
       libxml-rss-perl \
       libxml-simple-perl \
       libcrypt-cracklib-perl \
       libcrypt-dh-perl \
       libcrypt-openssl-rsa-perl \
       libauthen-passphrase-perl \
       libcryptx-perl \
       libcrypt-jwt-perl \
       libauthen-webauthn-perl \
       libcbor-xs-perl \
       libmath-random-secure-perl \
       libmail-dkim-perl \
       libmail-gnupg-perl \
       libgnupg-interface-perl \
       libtext-vcard-perl \
       libproc-processtable-perl \
       liburi-fetch-perl \
       libunicode-maputf8-perl \
       libclass-data-inheritable-perl \
       libio-compress-perl \
       libinline-perl \
       libgtop2-dev \
       libperl-dev \
       libglib2.0-dev \
       aspell-en \
       ca-certificates \
       perl \
       curl \
       build-essential \
       cpanminus \
       mariadb-client \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --home-dir /home/lj --shell /bin/bash --no-create-home --uid 1001 lj

# mod_perl needs the prefork MPM.
RUN a2dismod mpm_event mpm_worker; a2enmod mpm_prefork perl rewrite headers deflate remoteip

# Modules Ubuntu doesn't package (the full list is in cpanfile):
#   Digest::SHA1        deprecated; libdigest-sha-perl is Digest::SHA, a different module
#   Unicode::CheckUTF8  pure Perl
#   IP::Country::Fast, Geo::IP::PurePerl  apt has only the XS Geo::IP
#   GTop                apt has only the C library
RUN cpanm --notest --force \
       Digest::SHA1 \
       Unicode::CheckUTF8 \
       IP::Country::Fast \
       Geo::IP::PurePerl \
       GTop \
    && rm -rf /root/.cpanm

# Ubuntu 24.04's CryptX (0.080) bundles a libtommath with an integer
# overflow (CVE-2025-40914). The CPAN copy goes to /usr/local, which is
# earlier in @INC, so it is the one that loads. The apt package stays
# because Crypt::JWT and Authen::WebAuthn depend on it; image scanners
# will keep reporting it.
RUN cpanm --notest 'CryptX~>=0.087' \
    && rm -rf /root/.cpanm \
    && perl -MCryptX -e 'die "CryptX $CryptX::VERSION < 0.087\n" if $CryptX::VERSION < 0.087'


FROM base AS app

ENV LJHOME=/home/lj
WORKDIR /home/lj

COPY --chown=lj:lj . /home/lj
COPY --chown=lj:lj docker/httpd.conf /home/lj/etc/httpd.conf
COPY docker/entrypoint.sh /usr/local/bin/ij-entrypoint

RUN chmod 755 /usr/local/bin/ij-entrypoint \
    && mkdir -p /home/lj/temp /home/lj/var /config \
    && chown lj:lj /home/lj/temp /home/lj/var

EXPOSE 80
ENTRYPOINT ["/usr/local/bin/ij-entrypoint"]
CMD ["web"]
