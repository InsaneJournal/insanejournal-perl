# insanejournal-perl

The Perl code that runs [InsaneJournal](https://www.insanejournal.com), a
journaling and role-play community. It descends from the open-source
LiveJournal server code (1999-2008) and has been maintained and
extended by InsaneJournal since 2001.

The site is in the early stages of a gradual rewrite into TypeScript, with a
separate API and presentation layer. This repository is the current
production code and stays the reference for how the site behaves until each
part has been replaced.

## What is here

| Path | Contents |
| --- | --- |
| `cgi-bin/` | Core libraries (`LJ::*`), the request handler, BML runtime and site schemes |
| `htdocs/` | BML pages, JavaScript, CSS and images (the web root) |
| `bin/` | Maintenance jobs, background workers, database upgrade tools and data files |
| `src/s2/` | The S2 style-language compiler used for journal layouts |
| `t/` | Tests |
| `doc/` | Original LiveJournal server documentation, plus `ljconfig.pl.txt`, a sample configuration |
| `docker/`, `docs/` | Docker image, local setup and deployment notes |

## Stack

Apache 2.4 with mod_perl 2, MariaDB (one global database plus per-user
cluster databases), memcached, and background workers.

## Running it

A full local copy runs with Docker Compose:

```sh
cp docker/ljconfig.pl.example docker/ljconfig.pl
echo "IJ_PASSWORD_PEPPER=$(openssl rand -base64 32)" > .env
echo "IJ_SYSTEM_PASSWORD=$(openssl rand -hex 12)"   >> .env
docker compose build
docker compose run --rm setup
docker compose up -d
```

Then open <http://www.ij.localhost:8080/>. `docs/docker.md` covers the
details, configuration and production builds, and `docs/deploy/aws-ecs.md`
describes how InsaneJournal runs the same image on AWS.

## Site-specific code

InsaneJournal keeps a small private layer (payments, its shop, ads and a few
operational scripts) that is copied over this tree at build time. The code
loads that layer only when it is present: the `-local` files
(`cgi-bin/ljlib-local.pl`, `cgi-bin/modperl_subs-local.pl` and others) and
anything that calls `LJ::Pay` check for it first. Without it the site runs
with payments switched off.

## Licence

GNU General Public License, version 3 (see `LICENSE`). The original
LiveJournal code was released under GPL version 2 "or (at your option) any
later version"; its notice is kept in `LICENSE-LiveJournal.txt`. Some bundled
libraries carry their own licences in their file headers.

## Contributing

See `CONTRIBUTING.md`. Please report security problems privately, as
described in `SECURITY.md`, not in public issues.
