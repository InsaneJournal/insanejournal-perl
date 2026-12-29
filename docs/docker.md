# Running the site in Docker

The repository builds one image that runs every part of the site: the
web server, the background workers and the scheduled maintenance jobs.
`docker-compose.yml` adds MariaDB and memcached so you can run a full
copy on one machine.

## Quick start

You need Docker with the Compose plugin, and about 3 GB of disk.

```sh
cp docker/ljconfig.pl.example docker/ljconfig.pl
echo "IJ_PASSWORD_PEPPER=$(openssl rand -base64 32)" > .env
echo "IJ_SYSTEM_PASSWORD=$(openssl rand -hex 12)"   >> .env

docker compose build            # 5-10 minutes the first time
docker compose run --rm setup   # creates the database
docker compose up -d
```

Open <http://www.ij.localhost:8080/>. Browsers send every `*.localhost`
name to your own machine, so journal addresses such as
`http://someuser.ij.localhost:8080/` work without editing your hosts
file. (If a tool you use doesn't resolve `*.localhost`, add the names
you need to `/etc/hosts`.)

Create an account from the home page. A new account must confirm its
email address before it can comment, and the local copy sends no mail,
so mark it confirmed by hand:

```sh
docker compose exec db mariadb -ulj -pljpass livejournal \
  -e "UPDATE user SET status='A' WHERE user='yourname'"
docker compose restart memcached
```

The `system` account holds site-wide admin privileges. Its password is
the `IJ_SYSTEM_PASSWORD` in `.env`.

## After changing code

The code is copied into the image, so rebuild and restart:

```sh
docker compose build && docker compose up -d
```

Run `docker compose run --rm setup` again after pulling changes that
touch `bin/upgrading/`: new tables, columns, properties or translation
strings. It only adds what is missing, so it is safe to repeat.

To start again from an empty database: `docker compose down -v`.

## What runs where

| Service | Command | Role |
| --- | --- | --- |
| `web` | `web` | Apache 2.4 with mod_perl 2 on port 80 (8080 on your machine) |
| `worker-send-email` | `worker send-email` | One example background worker |
| `setup` | `setup` | Creates or upgrades the schema, loads base data and text, then exits |
| `db` | | MariaDB 11.4, with the settings in `docker/mariadb.cnf` |
| `memcached` | | Cache shared by web and workers |

The image's entrypoint (`docker/entrypoint.sh`) takes a role as its
first argument:

- `web` starts Apache in the foreground.
- `worker NAME` runs `bin/worker/NAME`. Each worker is a long-running
  process that takes jobs from the queue; run one container per worker.
  The ones a site normally needs are `send-email`, `process-esn`,
  `esn-process-sub`, `friendchange`, `lazy-cleanup`,
  `process-eventlogrecord`, `process-privacy`, `support-notify`,
  `birthday-notify`, `syn-suck` and `expunge-users`.
- `maint TASK...` runs scheduled maintenance tasks from
  `bin/maint/` through `bin/ljmaint.pl`, then exits. Run them from cron
  or another scheduler; `bin/maint/taskinfo.txt` lists them.
- `setup` runs `docker/setup.sh`.
- Anything else is run as a command, for example
  `docker compose run --rm web bash`.

## Configuration

The site reads `/config/ljconfig.pl`, which the entrypoint copies into
`cgi-bin/` at start. Mount it from wherever you keep configuration: a
bind mount here, a secret or a network file system in production. An
`/config/httpd.conf`, if present, replaces the image's Apache
configuration (`docker/httpd.conf`).

`docker/ljconfig.pl.example` sets only what a local copy needs;
`cgi-bin/ljdefaults.pl` fills in the rest, and `doc/ljconfig.pl.txt`
describes most settings. Settings that matter for a real site:

- `%PASSWORD_PEPPER_KEYS`: passwords are bcrypt hashes encrypted with
  this key, which is kept out of the database. Losing it makes every
  password unusable; to rotate it, add a new id and point
  `$PASSWORD_PEPPER_KEY_CURRENT_ID` at it.
- `%DBINFO`, `@CLUSTERS`: one global database plus one or more user
  clusters. Each user lives on one cluster; the example puts the global
  database and cluster 1 in the same MariaDB database.
- `$TURNSTILE_SITEKEY` and `$TURNSTILE_SECRET`: Cloudflare Turnstile on
  the comment and sign-up forms. Leave both unset to turn it off.
- `$SENDMAIL` or the SES settings for outgoing mail.

Environment variables read by `ljconfig.pl` have to be listed with
`PerlPassEnv` in `httpd.conf`, because mod_perl empties `%ENV` for each
request.

### MariaDB settings

The schema dates from MariaDB 10.1, and newer versions changed defaults
the code relies on. `docker/mariadb.cnf` restores them; use the same
settings on any server the site runs against:

```ini
sql_mode = NO_ENGINE_SUBSTITUTION,NO_AUTO_CREATE_USER
explicit_defaults_for_timestamp = OFF
innodb_strict_mode = OFF
character-set-server = latin1
collation-server = latin1_swedish_ci
```

The tables are latin1 and hold UTF-8 bytes, so don't convert them.

## Site-specific code

A site with its own private code builds a second image on top of this
one and copies its files over `/home/lj`:

```dockerfile
FROM insanejournal-perl:1.2.3
COPY --chown=lj:lj . /home/lj
```

The code loads site files when they exist: `cgi-bin/ljlib-local.pl`,
`cgi-bin/modperl_subs-local.pl`, `bin/upgrading/update-db-local.pl`,
`bin/upgrading/base-data-local.sql`, `htdocs/*.text.local` and others
named `-local`. Pages that take payments look for `LJ::Pay` and switch
themselves off without it, so the links to paid-account pages in the
default menus lead nowhere on a site that has none.

## Building for production

```sh
docker build -f docker/Dockerfile -t registry/insanejournal-perl:1.0.0 .
```

The base stage (system packages and Perl modules) is cached between
builds, so after the first one a build only copies the code.

Use a version tag for each build rather than only `latest`, so a
deployment can be rolled back to a known image. For ARM servers (AWS
Graviton) build with `docker buildx build --platform linux/arm64` or
both platforms at once.

Rebuild the base stage with `--pull --no-cache` regularly to pick up
Ubuntu security updates; a cached layer keeps the packages it was built
with.

See `docs/deploy/aws-ecs.md` for how InsaneJournal runs the image.
