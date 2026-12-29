# AGENTS.md

Notes for coding agents (and the people driving them) working on this
repository. Read `README.md` for what the project is and `CONTRIBUTING.md`
for the ground rules; this file covers the practical details an agent
needs to make a change that will be accepted.

## Before you start

- Open an issue before anything large and agree on the approach first.
  One focused change per pull request.
- Security problems go through GitHub's private vulnerability reporting
  (see `SECURITY.md`), never a public issue or pull request.
- Never put real user data in code, tests, fixtures, commit messages or
  issues: no real usernames, email addresses or journal content. Use
  `example.com` addresses and made-up names.
- Contributions are licensed GPL version 3, like the rest of the code.

## Layout

| Path | What lives there |
| --- | --- |
| `cgi-bin/` | Core libraries (`LJ::*`), the mod_perl request handler (`Apache/LiveJournal.pm`), the BML runtime (`Apache/BML.pm`) and site schemes |
| `htdocs/` | The web root: `.bml` pages, their `.bml.text` string files, JS, CSS, images |
| `bin/` | Maintenance tasks (`ljmaint.pl`), background workers (`bin/worker/`), and `bin/upgrading/` (schema, base data, translation strings) |
| `src/s2/` | The S2 style-language compiler for journal layouts |
| `t/` | Tests (`Test::More`, run with `prove`) |
| `docker/`, `docs/` | The site image, local Compose setup and deployment notes |
| `doc/` | Original LiveJournal server documentation; `doc/ljconfig.pl.txt` documents config options |

## Running it locally

Use Docker Compose; it runs the web server, one worker, MariaDB and
memcached. Full details are in `docs/docker.md`.

```sh
cp docker/ljconfig.pl.example docker/ljconfig.pl
echo "IJ_PASSWORD_PEPPER=$(openssl rand -base64 32)" > .env
echo "IJ_SYSTEM_PASSWORD=$(openssl rand -hex 12)"   >> .env
docker compose build
docker compose run --rm setup
docker compose up -d
```

The site is then at <http://www.ij.localhost:8080/>. The code is copied
into the image, so after any change run
`docker compose build && docker compose up -d`. Re-run
`docker compose run --rm setup` after changing anything under
`bin/upgrading/`; it only adds what is missing, so repeating it is safe.

## Tests

Most tests load `ljlib.pl` and need a configured site and a database, so
run them inside the Compose stack, where the container's entrypoint
installs the config first:

```sh
docker compose run --rm web prove t/                # everything
docker compose run --rm web prove -v t/caps.t       # one file
```

CI runs the whole suite, and it should pass. If a test fails before your
change, fix it or say so in the pull request; don't skip it.

A few tests with no site dependencies, such as `t/cleaner-link.t`, also
run straight from a checkout with `LJHOME=$PWD prove t/cleaner-link.t`.
If a test fails to load that way, run it in Compose instead.

Add a test in `t/` for any change with logic worth testing. Name the file
after the area it covers, as the existing ones are.

Continuous integration (`.github/workflows/docker.yml`) builds the image,
installs a fresh database and requests a handful of pages
(`/`, `/login.bml`, `/create.bml`, `/lostinfo.bml`, `/site/`, `/support/`,
`/userinfo.bml?user=system`), failing if any of them shows
`BML code error`, `[Error:` or `[missing string`, then runs `prove t/`.
Check the same pages,
plus the ones you touched, in your local copy before opening a pull
request.

## Conventions and gotchas

- **mod_perl 2, not mod_perl 1.** Methods on the request object come from
  separate modules. A `Can't locate object method "X" via package
  "Apache2::RequestRec"` error means the file is missing a
  `use Apache2::RequestUtil ()` (or `Apache2::Response`,
  `Apache2::SubRequest`, ...). Environment variables passed with
  `PassEnv` arrive in `$r->subprocess_env`, not `%ENV`, and `%ENV` is
  empty at request time. Any variable that `ljconfig.pl` reads must also
  be listed with `PerlPassEnv` in `docker/httpd.conf`.
- **User-visible strings** for a page live in the `.bml.text` file beside
  it, and site-wide strings in `bin/upgrading/en.dat`. A page that renders
  `[missing string ...]` is missing one of these; `setup` loads them with
  `bin/upgrading/texttool.pl load`.
- **Schema changes** go in `bin/upgrading/update-db-general.pl` (global
  and cluster tables), and new user or log properties in
  `bin/upgrading/proplists.dat`. They must apply cleanly to an existing
  database as well as a fresh one: CI installs from scratch, but the live
  site upgrades in place.
- **The private layer.** InsaneJournal copies a small private layer
  (payments, its shop, ads) over this tree when it builds the production
  image. That code is not here, and this repository must run without it.
  Guard any call into it, as the existing code does:
  `return '' unless defined &LJ::Pay::item_price;`. Don't add new
  dependencies on it.
- **The database** is MariaDB with `latin1` tables that hold UTF-8 bytes,
  and no strict SQL mode (see `docker/mariadb.cnf`). Don't change table
  charsets or rely on strict-mode behaviour.
- **Site-specific code stays out.** Anything only one site needs belongs
  in that site's own `*-local.*` files or hooks (`LJ::run_hooks`, see
  `cgi-bin/ljhooks.pl`). Other LiveJournal-family sites run close
  relatives of this code, so keep URLs, table names and string keys
  stable unless the change is about them.
- **Comments explain why** and must make sense on their own: no ticket
  numbers, issue links or internal references in code. The same applies
  to description strings stored in the database (`proplists.dat`,
  `base-data.sql`), which admins see.
- **Dependencies.** New CPAN modules go in `cpanfile`; new system
  packages in `docker/Dockerfile`. Say why in the pull request.
- **Security-sensitive code.** Escape everything you put into a page
  (`LJ::ehtml` for HTML, `LJ::ejs` for JavaScript, `LJ::eurl` for URLs),
  use placeholders in SQL, and check the
  form auth token (`LJ::check_form_auth`) on any POST that changes state.
  The `t/` directory has tests for the auth and HTML-cleaner code to
  follow as examples.

## Repository quirks

- A few images in `htdocs/img/` differ only by case (for example
  `Journal.gif` and `journal.gif`). On a case-insensitive filesystem (macOS, Windows) one of
  each pair will show as modified after cloning. Leave them alone and
  don't commit them; stage only the files you changed.

## Pull requests

- Base your branch on `main` and keep it to one change.
- Describe what changed, why, and how you tested it (which tests, which
  pages you loaded).
- Never commit secrets, `docker/ljconfig.pl` or `.env`.
- Say in the description that an agent helped write the change, and make
  sure a person has reviewed the diff before it is submitted.
